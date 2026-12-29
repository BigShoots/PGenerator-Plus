#!/usr/bin/perl

use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use Errno qw(EINTR);
use File::Path qw(make_path);
use IO::Select ();
use IO::Socket::INET ();
use JSON::PP ();
use MIME::Base64 ();
use POSIX qw(strftime);
use Time::HiRes qw(sleep time);
BEGIN {
 my $script_dir=__FILE__;
 $script_dir=~s{/[^/]+\z}{};
 unshift @INC,"$script_dir/../share/PGenerator";
}
use PGMath qw(
 delta_e_2000_xyz delta_e_itp_xyz matrix3_inverse matrix3_multiply
 matrix3_vector_multiply pq_decode_normalized pq_encode_normalized xyz_to_ictcp
);
use PGCalibrationMath qw(
 autocal_xy_to_xyz_unit bounded_number calibration_rgb_to_xyz_matrix
 calibration_target_context gamut_xy_definition
 dpg_smooth_blend_index named_gamut_matrix smooth_dpg_low_end
 target_linear_for_context target_relative_luminance_for_context
);
use PGMeterReading qw(reading_xyz);
use PGAutomation ();
use PGCalibrationLog ();
use PGSignalCode qw(signal_code_policy signal_percent_to_code);
use PGAutomationProcessing ();
use PGLutFineTune ();
use PGLGCapabilities qw(resolve_lg_capabilities lg_scoped_request_payload);

our $PGAC_LOADED = 0;
eval { require '/usr/share/PGenerator/PGAutoCalRun.pm'; $PGAC_LOADED = 1; 1 };
our $LG_3D_AUTOMATION_TOKEN = "";
our $LG_3D_REQUEST_CONTEXT = {};
our $LG_3D_SETTINGS_EPOCH = 0;

my $config_file = shift || "/tmp/meter_lg_3d_autocal_config.json";
my $state_file = shift || "/tmp/meter_lg_3d_autocal.json";
my $stop_file = shift || "/tmp/meter_lg_3d_autocal.stop";
my $api_host = "127.0.0.1";
my $api_port = 80;
my $json = JSON::PP->new->canonical(1);
my $cancelled = 0;

$SIG{TERM} = sub { $cancelled = 1; };
$SIG{INT} = sub { $cancelled = 1; };

sub json_true { return JSON::PP::true; }
sub json_false { return JSON::PP::false; }
sub json_bool {
 my ($value)=@_;
 return $value ? json_true() : json_false();
}

sub lg_payload_grid_for_config {
 my ($config)=@_;
 return 0 if(ref($config) ne "HASH");
 my $explicit=int($config->{"payload_lut_size"}||0);
 return $explicit if(($explicit == 17 || $explicit == 33) && $config->{"fixture_mode"});
 my $generation=(ref($config->{"lg_generation"}) eq "HASH")
  ? $config->{"lg_generation"}
  : ((ref($config->{"preflight_lg_generation"}) eq "HASH") ? $config->{"preflight_lg_generation"} : {});
 if(ref($generation) eq "HASH" && keys(%{$generation})) {
  my $resolved=eval { resolve_lg_capabilities($generation) };
  my $frozen=$config->{"preflight_generation_profile"};
  if(ref($frozen) eq "HASH") {
   return 0 if(!ref($resolved) || !$frozen->{"capability_profile_hash"}
    || $frozen->{"capability_profile_hash"} ne ($resolved->{"capability_profile_hash"}||""));
  }
  my $grid=(ref($resolved) eq "HASH" && ref($resolved->{"data"}) eq "HASH"
   && ref($resolved->{"data"}{"calibration"}) eq "HASH"
   && ref($resolved->{"data"}{"calibration"}{"three_d_lut"}) eq "HASH")
   ? int($resolved->{"data"}{"calibration"}{"three_d_lut"}{"grid_size"}||0) : 0;
  return $grid if($resolved->{"platform_profile_applied"} && ($grid == 17 || $grid == 33));
 }
 # Fixtures predate capability manifests and exercise maths, not a TV write.
 return 33 if($config->{"fixture_mode"});
 return 0;
}

sub lg_3d_grid_from_value_count {
 my ($count)=@_;
 return 17 if(defined($count) && int($count) == 17**3*3);
 return 33 if(defined($count) && int($count) == 33**3*3);
 return 0;
}

sub ramp_levels { return (0,2,5,8,12,16,20,30,40,50,60,70,80,88,94,98,100); }

# Multi-level WRGB skeleton levels (percent). Used by method=skeleton/hybrid when
# the client does not send an expanded lattice_patches list.
sub skeleton_levels {
 return (0,5,10,20,30,40,50,60,70,80,90,100);
}

# Volume-profile methods measure more than the 5-point matrix corners and feed
# residual construction (lattice / skeleton / hybrid).
sub is_volume_profile_method {
 my ($method)=@_;
 $method=lc($method||"");
 return ($method eq "lattice" || $method eq "skeleton" || $method eq "hybrid") ? 1 : 0;
}
# Methods that carry multi-level primary ramps and therefore solve via the
# measured-response INVERSE (build_measured_forward_model + fm_invert) instead
# of the matrix-baseline + residual grid. Lattice stays on the residual path.
sub forward_model_method {
 my ($method)=@_;
 $method=lc($method||"");
 return ($method eq "skeleton" || $method eq "hybrid") ? 1 : 0;
}

sub describe_and_exit {
 print $json->encode({
  status => "ok",
  default_method => "matrix",
  methods => ["matrix","ramp","lattice","skeleton","hybrid","imported"],
  lut_size => 17,
  cube_lut_size => 17,
  payload_lut_size => undef,
  payload_lut_sizes => [17,33],
  payload_lut_size_policy => "resolved from the connected LG internal platform",
  payload_bits => 12,
  payload_endianness => "little-endian uint16",
  payload_axis_order => "R fastest, G middle, B slowest",
  payload_channel_order => "RGB values per node",
  cube_axis_order => "R fastest, G middle, B slowest (standard .cube)",
  signal_modes => ["sdr","hdr10"],
  # HDR10 profiles with the five matrix readings; fine_tune_after corrects
  # the LUT made from them. Imported is upload-only.
  hdr10_methods => ["matrix","imported"],
  target_gamuts => ["bt709","p3d65","p3dci","bt2020"],
  target_gammas => ["bt1886","2.2","2.4","srgb","st2084"],
  ramp_levels => [ramp_levels()],
  skeleton_levels => [skeleton_levels()],
  ramp_profile_patch_count => 65,
  ramp_drift => "start/end WRGB anchors with time-interpolated 3x3 correction",
  model => "per-luminance-level additive XYZ contributions",
  neutral_axis => "exact diagonal identity after current 1D greyscale path; grey-balanced neighbours on legacy LG generations",
  inverse => "per-level native matrix inverse, channel EOTF lookup, clamp, peak normalize",
 });
 exit 0;
}

describe_and_exit() if($config_file eq "--describe");

sub log_line {
 my ($message)=@_;
 $message="" if(!defined($message));
 print STDERR "[".PGCalibrationLog::timestamp()."] $message\n";
}

sub read_file {
 my ($path)=@_;
 return "" if(!defined($path) || !-f $path);
 local $/;
 open(my $fh,"<",$path) or return "";
 binmode($fh);
 my $data=<$fh>;
 close($fh);
 return defined($data) ? $data : "";
}

sub write_file {
 my ($path,$data,$binary)=@_;
 return 0 if(!defined($path) || $path eq "");
 my $dir=$path;
 $dir=~s{/[^/]+$}{};
 eval { make_path($dir) if($dir ne "" && !-d $dir); 1; } or return 0;
 my $tmp="$path.tmp";
 open(my $fh,">",$tmp) or return 0;
 binmode($fh) if($binary);
 print $fh (defined($data) ? $data : "");
 close($fh);
 chmod(0666,$tmp);
 return rename($tmp,$path) ? 1 : 0;
}

sub decode_json_safe {
 my ($raw,$fallback)=@_;
 $fallback={} if(!defined($fallback));
 return $fallback if(!defined($raw) || $raw eq "");
 my $data;
 eval { $data=$json->decode($raw); 1; } or return $fallback;
 return defined($data) ? $data : $fallback;
}

sub write_state {
 my ($state)=@_;
 PGAutomation::stamp_worker_state($state,$LG_3D_REQUEST_CONTEXT);
 # Never let an unencodable value (scalar/code ref) in $state kill the
 # worker: the error handlers themselves call write_state, so an encode
 # die here cascades straight to process death (seen 2026-07-03: a
 # ref-to-hashref in a pass field killed a full autocal mid-shadow).
 my $encoded;
 my $published=$state;
 eval { $encoded=$json->encode($state); 1; } or do {
  my $err=$@; $err=~s/[\r\n]+/ /g;
  log_line("write_state: state not encodable, writing minimal state: ".$err);
  my %fallback;
  foreach my $k (keys %{$state}) {
   my $v=$state->{$k};
   next if(ref($v) && ref($v) !~ /^(HASH|ARRAY|JSON::PP::Boolean)$/);
   eval { $json->encode({ $k => $v }); $fallback{$k}=$v; 1; } or next;
  }
  $fallback{"state_encode_error"}=$err;
  $encoded=$json->encode(\%fallback);
  $published=\%fallback;
 };
 my $written=write_file($state_file,$encoded,0);
 # Automation polls the status route every two seconds and reads only the
 # keys in PGAutomation::WORKER_STATUS_SUMMARY_KEYS, so a small sidecar beside
 # the state file serves its summary view, built from the object actually
 # written. The daemon ignores a sidecar older than the state file, so a
 # failure here only costs the poller a full decode; it must never break the
 # state write.
 eval { write_file("$state_file.summary",$json->encode(PGAutomation::worker_status_summary($published)),0); 1; }
  or log_line("write_state: summary sidecar not written: ".($@||"unknown error"));
 return $written;
}

# Set while a stop has to wait: a LUT write in progress, and putting the best
# LUT back after a fine tune was stopped.
our $LG_3D_HOLD_CANCEL=0;
sub cancelled {
 return 0 if($LG_3D_HOLD_CANCEL);
 return 1 if($cancelled);
 return 1 if(-f $stop_file);
 return 0;
}

sub api_json {
 my @args=@_;
 return PGCalibrationLog::api_call('3D LUT',PGCalibrationLog::from_config($LG_3D_REQUEST_CONTEXT),$args[0]||'GET',$args[1],$args[2],$args[3]||30,
  sub {api_json_impl(@args)});
}

sub api_json_impl {
 my ($method,$path,$payload,$timeout)=@_;
 $method ||= "GET";
 # Recheck processing once after a calibration write, not once per patch.
 $LG_3D_SETTINGS_EPOCH++ if $method eq 'POST'
  && $path =~ m{^/api/lg/(?:1d-dpg/upload|hdr-tone-map/upload|3d-lut/(?:upload|reset|probe)|calibration-mode)$};
 $timeout ||= 30;
 $timeout=1 if($timeout < 1);
 my $request_payload=$payload;
 $request_payload=lg_scoped_request_payload($path,$request_payload,$LG_3D_REQUEST_CONTEXT);
 if($method ne "GET" && ref($payload) eq "HASH"
    && $LG_3D_AUTOMATION_TOKEN=~/^[A-Za-z0-9_.:-]{8,200}$/) {
  $request_payload={%{$request_payload},automation_token=>$LG_3D_AUTOMATION_TOKEN};
 }
 my $body=defined($request_payload) ? $json->encode($request_payload) : "";
 my $deadline=time()+$timeout;
 my $socket=IO::Socket::INET->new(PeerHost=>$api_host,PeerPort=>$api_port,Proto=>"tcp",Timeout=>$timeout);
 return { status=>"error", message=>"Web UI API is unavailable" } if(!$socket);
 $socket->autoflush(1);
 my $request="$method $path HTTP/1.1\r\nHost: $api_host\r\nConnection: close\r\nAccept: application/json\r\n";
 $request .= PGCalibrationLog::header_line();
 if($method ne "GET") {
  $request.="Content-Type: application/json\r\nContent-Length: ".length($body)."\r\n\r\n".$body;
 } else {
  $request.="\r\n";
 }
 print $socket $request;
 my $raw="";
 my $buf="";
 my $selector=IO::Select->new($socket);
 while(1) {
  return { status=>"error", message=>"cancelled" } if(cancelled());
  my $remaining=$deadline-time();
  if($remaining <= 0) {
   close($socket);
   return { status=>"error", message=>"Web UI API timed out during $path" };
  }
  my @ready=$selector->can_read($remaining > 1 ? 1 : $remaining);
  next if(!@ready);
  my $len=sysread($socket,$buf,8192);
  if(!defined($len)) {
   next if($! == EINTR);
   close($socket);
   return { status=>"error", message=>"Web UI API read failed during $path" };
  }
  last if($len == 0);
  $raw.=$buf;
 }
 close($socket);
 my (undef,$content)=split(/\r?\n\r?\n/,$raw,2);
 $content="" if(!defined($content));
 my $result=decode_json_safe($content,{});
 return $result if(ref($result) eq "HASH" && %{$result});
 return { status=>"error", message=>"Invalid Web UI API response" };
}

sub clamp {
 my ($v,$lo,$hi)=@_;
 $v=0 if(!defined($v));
 return $lo if($v < $lo);
 return $hi if($v > $hi);
 return $v;
}

sub sanitize_name {
 my ($text)=@_;
 $text="" if(!defined($text));
 $text=~s/[^A-Za-z0-9_.-]+/_/g;
 $text=~s/^_+|_+$//g;
 return $text || "lg";
}

sub format_percent {
 my ($v)=@_;
 $v=0 if(!defined($v));
 my $s=sprintf("%.3f",$v+0);
 $s=~s/0+$//;
 $s=~s/\.$//;
 return $s;
}

sub first_nonempty {
 foreach my $value (@_) {
  next if(!defined($value));
  my $text="$value";
  $text=~s/^\s+|\s+$//g;
  return $text if($text ne "");
 }
 return "";
}

sub compact_token {
 my ($value)=@_;
 $value="" if(!defined($value));
 $value=lc($value);
 $value=~s/^\s+|\s+$//g;
 $value=~s/[^a-z0-9]+//g;
 return $value;
}

sub sanitize_signal_mode {
 my $raw=first_nonempty(@_);
 $raw="sdr" if($raw eq "");
 my $token=compact_token($raw);
 return ("sdr",undef) if($token eq "" || $token eq "sdr" || $token eq "rec709" || $token eq "bt709");
 return ("hdr10",undef) if($token eq "hdr" || $token eq "hdr10" || $token eq "pq" || $token eq "st2084");
 return ("sdr","Unsupported signal mode '$raw' for LG 3D LUT Auto Cal");
}

# The HDR 1D DPG is calibrated to a display gamma (2.2 by convention here,
# matching the greyscale calibration domain) while the HDR signal and the
# post-cal series reads stay PQ (st2084). The 3D LUT sits on top of the
# DPG-calibrated panel, so it must SOLVE in the DPG's gamma domain: encoding
# the per-channel correction with PQ (channel_inverse_level via target_gamma)
# inflates the small cross-channel drive (~25x, PQ is steep near black) and
# desaturates colours toward yellow. Plumbed from config (dpg_gamma /
# greyscale_target_gamma); defaults to 2.2 for HDR when not supplied. SDR's
# DPG matches its target gamma, so SDR is unchanged. The signal EOTF (st2084)
# is kept separately for reporting and the series reads.
sub dpg_calibration_gamma {
 my ($config,$signal_mode,$signal_gamma)=@_;
 $signal_mode=lc($signal_mode||"sdr");
 my $raw=compact_token(first_nonempty($config->{"dpg_gamma"},$config->{"greyscale_target_gamma"},$config->{"dpg_calibration_gamma"}));
 return "2.2" if($raw eq "22" || $raw eq "gamma22");
 return "2.4" if($raw eq "24" || $raw eq "gamma24");
 return "bt1886" if($raw eq "bt1886" || $raw eq "1886");
 return "srgb" if($raw eq "srgb");
 return "2.2" if($signal_mode eq "hdr10");
 return $signal_gamma;
}

sub sanitize_target_gamut {
 my ($raw,$signal_mode)=@_;
 $raw=first_nonempty($raw);
 my $default=(defined($signal_mode) && lc($signal_mode) eq "hdr10") ? "bt2020" : "bt709";
 my $token=compact_token($raw);
 return $default if($token eq "" || $token eq "auto");
 return "p3d65" if($token eq "p3" || $token eq "p3d65" || $token eq "displayp3");
 return "p3dci" if($token eq "dci" || $token eq "dcip3" || $token eq "p3dci");
 return "bt2020" if($token eq "2020" || $token eq "rec2020" || $token eq "bt2020");
 return $default;
}

sub sanitize_target_gamma {
 my ($raw,$signal_mode)=@_;
 my $is_hdr=(defined($signal_mode) && lc($signal_mode) eq "hdr10") ? 1 : 0;
 my $default=$is_hdr ? "st2084" : "bt1886";
 $raw=first_nonempty($raw);
 return $default if($raw eq "");
 my $token=compact_token($raw);
 return "bt1886" if($token eq "bt1886" || $token eq "1886");
 return "srgb" if($token eq "srgb");
 return "2.2" if($token eq "22" || $token eq "gamma22");
 return "2.4" if($token eq "24" || $token eq "gamma24");
 return $is_hdr ? "st2084" : "bt1886" if($token eq "st2084" || $token eq "smpte2084" || $token eq "pq");
 return $default;
}

sub signal_mode_label {
 my ($signal_mode)=@_;
 $signal_mode=lc($signal_mode||"sdr");
 return "HDR10" if($signal_mode eq "hdr10");
 return "SDR";
}

sub target_gamut_label {
 my ($target_gamut)=@_;
 $target_gamut=sanitize_target_gamut($target_gamut);
 return "P3-D65" if($target_gamut eq "p3d65");
 return "P3-DCI" if($target_gamut eq "p3dci");
 return "BT.2020" if($target_gamut eq "bt2020");
 return "BT.709";
}

sub target_gamma_label {
 my ($target_gamma)=@_;
 $target_gamma=lc($target_gamma||"bt1886");
 return "BT.1886" if($target_gamma eq "bt1886");
 return "sRGB" if($target_gamma eq "srgb");
 return "ST2084" if($target_gamma eq "st2084");
 return $target_gamma;
}

# Bit-depth aware patch code generation: when max_bpc >= 10 (10-bit link),
# the 8-bit codes below would land on a 10-bit wire as ~23% signal (e.g.
# 8-bit 235 / 1023 = 23%), crushing the entire stimulus range. Mirror the
# webui.pm greyscale fix (commit 79b2c2c9): 10-bit Limited = min 64, span 876
# (matches the HDR10 10-bit Limited table: 100% -> 940), 10-bit Full = min 0,
# span 1023 (matches the HDR10 10-bit Full table: 100% -> 1023). Default
# to 8-bit when max_bpc is missing or empty so legacy callers keep their
# existing wire format.
my %PATCH_SIGNAL_CODE_POLICIES;
sub patch_signal_code_policy {
 my ($signal_range,$max_bpc)=@_;
 my $limited=(!defined($signal_range) || $signal_range eq ""
  || int($signal_range)==1) ? 1 : 0;
 my $bits=(!defined($max_bpc) || $max_bpc eq ""
  || int($max_bpc)>=10) ? 10 : 8;
 my $key="$limited:$bits";
 return $PATCH_SIGNAL_CODE_POLICIES{$key}
  if($PATCH_SIGNAL_CODE_POLICIES{$key});
 my $policy=signal_code_policy({
  signal_mode=>"sdr",
  pattern_range=>($limited ? "limited" : "full"),
  transport_range=>($limited ? "limited" : "full"),
  max_bpc=>$bits,
 });
 die "Unable to resolve 3D patch signal-code policy\n" if(!$policy);
 $PATCH_SIGNAL_CODE_POLICIES{$key}=$policy;
 return $policy;
}

sub patch_code_for_percent {
 my ($pct,$signal_range,$max_bpc)=@_;
 my $result=signal_percent_to_code(
  patch_signal_code_policy($signal_range,$max_bpc),$pct);
 die "Unable to convert 3D patch signal percent\n" if(!$result);
 return $result->{code};
}

sub patch_code_for_8bit_value {
 my ($value,$signal_range,$max_bpc)=@_;
 $value=clamp($value,0,255);
 my $result=signal_percent_to_code(
  patch_signal_code_policy($signal_range,$max_bpc),$value/255*100);
 die "Unable to convert 3D patch byte\n" if(!$result);
 return $result->{code};
}

sub patch_step {
 my ($kind,$level,$phase,$config)=@_;
 my $signal_range=$config->{"pattern_signal_range"}||$config->{"signal_range"}||"1";
 my $max_bpc=$config->{"max_bpc"}||"";
 my $code=patch_code_for_percent($level,$signal_range,$max_bpc);
 my $black_code=patch_code_for_percent(0,$signal_range,$max_bpc);
 my %rgb=(r=>$black_code,g=>$black_code,b=>$black_code);
 if($kind eq "white") { %rgb=(r=>$code,g=>$code,b=>$code); }
 elsif($kind eq "red") { $rgb{r}=$code; }
 elsif($kind eq "green") { $rgb{g}=$code; }
 elsif($kind eq "blue") { $rgb{b}=$code; }
 my $name=($phase ? "$phase " : "").uc(substr($kind,0,1))." ".format_percent($level)."%";
 my $input_max=(!defined($max_bpc) || $max_bpc eq "" || int($max_bpc) >= 10) ? 1023 : 255;
 return {
  kind => $kind,
  level => $level+0,
  phase => $phase||"profile",
  name => $name,
  ire => $level+0,
  stimulus => $level+0,
  signal_r_pct => ($kind eq "white" || $kind eq "red") ? $level+0 : 0,
  signal_g_pct => ($kind eq "white" || $kind eq "green") ? $level+0 : 0,
  signal_b_pct => ($kind eq "white" || $kind eq "blue") ? $level+0 : 0,
  r => $rgb{r},
  g => $rgb{g},
  b => $rgb{b},
  input_max => $input_max,
  pattern_signal_range => "$signal_range",
  signal_range => "$signal_range",
 };
}

sub high_low_stride_381 {
 my (@items)=@_;
 @items=sort { ($a->{"level"}||0) <=> ($b->{"level"}||0) || ($a->{"kind"}||"") cmp ($b->{"kind"}||"") } @items;
 my @hi_low;
 while(@items) {
  push @hi_low,pop @items;
  push @hi_low,shift @items if(@items);
 }
 my $n=scalar(@hi_low);
 return @hi_low if($n <= 2);
 my @out;
 my %used;
 my $idx=381 % $n;
 for(my $i=0;$i<$n;$i++) {
  $idx=($idx+1)%$n while($used{$idx});
  push @out,$hi_low[$idx];
  $used{$idx}=1;
  $idx=($idx+381)%$n;
 }
 return @out;
}

sub build_matrix_steps {
 my ($config)=@_;
 return (
  patch_step("white",100,"profile",$config),
  patch_step("red",100,"profile",$config),
  patch_step("green",100,"profile",$config),
  patch_step("blue",100,"profile",$config),
  patch_step("black",0,"profile",$config),
 );
}

sub build_ramp_steps {
 my ($config)=@_;
 my @levels=ramp_levels();
 my @steps;
 push @steps,patch_step("black",0,"profile",$config);
 foreach my $kind (qw(white red green blue)) {
  push @steps,patch_step($kind,100,"drift_start",$config);
 }
 my @profile;
 foreach my $level (@levels) {
  next if($level <= 0 || $level >= 100);
  foreach my $kind (qw(white red green blue)) {
   push @profile,patch_step($kind,$level,"profile",$config);
  }
 }
 push @steps,high_low_stride_381(@profile);
 foreach my $kind (qw(white red green blue)) {
  push @steps,patch_step($kind,100,"drift_end",$config);
 }
 return @steps;
}

# Lattice profiling (method=lattice): the client expands the chosen lattice
# series (meterLatticeExpandPatches — corners W,R,G,B,K lead) and posts the
# nodes as percent triplets in lattice_patches. Wire codes are computed HERE
# from this run's range/bit-depth (same rule as patch_step) so the profile
# always matches the live link, exactly like the matrix path. Corner nodes
# get their matrix kinds (white/red/green/blue/black) so model_from_readings'
# corner extraction works unchanged; interior nodes are kind "node" — the
# matrix baseline ignores them and build_residual_grid consumes them, the
# same split run_solve_only uses for the offline lattice solve.
# Shared percent-triplet -> profile step builder for lattice / skeleton / hybrid.
# Pure primaries at 100% and black/white are tagged for matrix_from_readings;
# all other nodes are kind "node" and feed residual construction.
sub _volume_steps_from_percent_patches {
 my ($config,$patches)=@_;
 return () if(ref($patches) ne "ARRAY" || !@{$patches});
 my $signal_range=$config->{"pattern_signal_range"}||$config->{"signal_range"}||"1";
 my $max_bpc=$config->{"max_bpc"}||"";
 my $input_max=(!defined($max_bpc) || $max_bpc eq "" || int($max_bpc) >= 10) ? 1023 : 255;
 my @steps;
 my %seen;
 foreach my $p (@{$patches}) {
  next if(ref($p) ne "HASH");
  my ($pr,$pg,$pb);
  if(defined($p->{"name"}) && $p->{"name"} =~ m{^([0-9.]+)/([0-9.]+)/([0-9.]+)$}) {
   ($pr,$pg,$pb)=($1,$2,$3);
  } elsif(defined($p->{"r_pct"}) && defined($p->{"g_pct"}) && defined($p->{"b_pct"})) {
   ($pr,$pg,$pb)=($p->{"r_pct"},$p->{"g_pct"},$p->{"b_pct"});
  } else {
   next;
  }
  ($pr,$pg,$pb)=map { clamp($_+0,0,100) } ($pr,$pg,$pb);
  my $name=format_percent($pr)."/".format_percent($pg)."/".format_percent($pb);
  next if($seen{$name}++);
  last if(@steps >= 2000);
  my $kind="node"; my $level=($pr+$pg+$pb)/3;
  if($pr>=99.9 && $pg>=99.9 && $pb>=99.9) { $kind="white"; $level=100; }
  elsif($pr<=0.1 && $pg<=0.1 && $pb<=0.1) { $kind="black"; $level=0; }
  elsif($pr>=99.9 && $pg<=0.1 && $pb<=0.1) { $kind="red"; $level=100; }
  elsif($pg>=99.9 && $pr<=0.1 && $pb<=0.1) { $kind="green"; $level=100; }
  elsif($pb>=99.9 && $pr<=0.1 && $pg<=0.1) { $kind="blue"; $level=100; }
  push @steps,{
   kind => $kind,
   level => $level+0,
   phase => "profile",
   name => $name,
   ire => int($level+0.5),
   stimulus => $level+0,
   signal_r_pct => $pr+0,
   signal_g_pct => $pg+0,
   signal_b_pct => $pb+0,
   r => patch_code_for_percent($pr,$signal_range,$max_bpc),
   g => patch_code_for_percent($pg,$signal_range,$max_bpc),
   b => patch_code_for_percent($pb,$signal_range,$max_bpc),
   input_max => $input_max,
   pattern_signal_range => "$signal_range",
   signal_range => "$signal_range",
  };
 }
 return @steps;
}

sub build_lattice_steps {
 my ($config)=@_;
 return _volume_steps_from_percent_patches($config,$config->{"lattice_patches"});
}

# Multi-level WRGB skeleton (edges only). Prefer client-expanded lattice_patches;
# otherwise expand skeleton_levels server-side.
sub build_skeleton_steps {
 my ($config)=@_;
 my $patches=$config->{"lattice_patches"};
 if(ref($patches) eq "ARRAY" && @{$patches}) {
  return _volume_steps_from_percent_patches($config,$patches);
 }
 my @levels=skeleton_levels();
 if(ref($config->{"skeleton_levels"}) eq "ARRAY" && @{$config->{"skeleton_levels"}}) {
  @levels=map { clamp($_+0,0,100) } @{$config->{"skeleton_levels"}};
 }
 my @patches;
 push @patches,{ name=>"0/0/0", r_pct=>0, g_pct=>0, b_pct=>0 };
 foreach my $L (@levels) {
  next if($L <= 0);
  push @patches,{ name=>format_percent($L)."/".format_percent($L)."/".format_percent($L), r_pct=>$L, g_pct=>$L, b_pct=>$L };
  push @patches,{ name=>format_percent($L)."/0/0", r_pct=>$L, g_pct=>0, b_pct=>0 };
  push @patches,{ name=>"0/".format_percent($L)."/0", r_pct=>0, g_pct=>$L, b_pct=>0 };
  push @patches,{ name=>"0/0/".format_percent($L), r_pct=>0, g_pct=>0, b_pct=>$L };
 }
 return _volume_steps_from_percent_patches($config,\@patches);
}

# Hybrid = skeleton edges + lattice interiors (client usually merges already).
sub build_hybrid_steps {
 my ($config)=@_;
 my $patches=$config->{"lattice_patches"};
 if(ref($patches) eq "ARRAY" && @{$patches}) {
  return _volume_steps_from_percent_patches($config,$patches);
 }
 # Fallback: skeleton only if no client patches.
 return build_skeleton_steps($config);
}

sub vec_add { return [ $_[0][0]+$_[1][0], $_[0][1]+$_[1][1], $_[0][2]+$_[1][2] ]; }
sub vec_sub { return [ $_[0][0]-$_[1][0], $_[0][1]-$_[1][1], $_[0][2]-$_[1][2] ]; }
sub vec_scale { return [ $_[0][0]*$_[1], $_[0][1]*$_[1], $_[0][2]*$_[1] ]; }

sub matrix_from_columns {
 my ($r,$g,$b)=@_;
 return [
  [ $r->[0], $g->[0], $b->[0] ],
  [ $r->[1], $g->[1], $b->[1] ],
  [ $r->[2], $g->[2], $b->[2] ],
 ];
}

# Target white chosen on the calibration card (D93, an alternative white point,
# a measured or typed x / y). Undefined means the gamut keeps its own white.
# The greyscale stage has already calibrated the neutral axis to this white, so
# the colour targets are built around the same white: the standard primaries
# with this white in place of D65. Built on D65 they would pull near-neutral
# colours back toward D65 beside a neutral axis that is somewhere else.
my $AUTOCAL3D_TARGET_WHITE;
my %_autocal3d_custom_white_matrix_cache;

sub autocal3d_set_target_white {
 my ($config)=@_;
 $AUTOCAL3D_TARGET_WHITE=undef;
 %_autocal3d_custom_white_matrix_cache=();
 return undef if(ref($config) ne "HASH" || !$config->{"custom_d65_enabled"});
 my ($x,$y)=($config->{"target_white_x"},$config->{"target_white_y"});
 return undef if(!defined($x) || !defined($y));
 return undef if("$x" !~ /^\d*\.?\d+\z/ || "$y" !~ /^\d*\.?\d+\z/);
 ($x,$y)=($x+0,$y+0);
 return undef if($x <= 0 || $y <= 0 || $x+$y >= 1);
 # The DCI white is part of that target, so a custom white does not apply.
 return undef if(sanitize_target_gamut($config->{"target_gamut"}) eq "p3dci");
 $AUTOCAL3D_TARGET_WHITE=[$x,$y];
 return $AUTOCAL3D_TARGET_WHITE;
}

sub autocal3d_target_white_xy {
 return @{$AUTOCAL3D_TARGET_WHITE} if(ref($AUTOCAL3D_TARGET_WHITE) eq "ARRAY");
 return (0.3127,0.3290);
}

sub rgb_to_xyz_matrix_for_gamut {
 my ($target_gamut)=@_;
 $target_gamut=sanitize_target_gamut($target_gamut);
 if(ref($AUTOCAL3D_TARGET_WHITE) eq "ARRAY" && $target_gamut ne "p3dci") {
  if(!exists($_autocal3d_custom_white_matrix_cache{$target_gamut})) {
   my $definition=gamut_xy_definition($target_gamut);
   $definition->{"white"}=[@{$AUTOCAL3D_TARGET_WHITE}] if(ref($definition) eq "HASH");
   $_autocal3d_custom_white_matrix_cache{$target_gamut}=ref($definition) eq "HASH"
    ? calibration_rgb_to_xyz_matrix($definition,caller_contract=>"autocal3d") : undef;
  }
  return $_autocal3d_custom_white_matrix_cache{$target_gamut}
   if(ref($_autocal3d_custom_white_matrix_cache{$target_gamut}) eq "ARRAY");
 }
 return named_gamut_matrix($target_gamut,matrix_source=>"derived",
  caller_contract=>"autocal3d");
}

sub rgb_to_xyz_for_gamut {
 my ($target_gamut,$r,$g,$b,$white_y)=@_;
 $white_y=100 if(!defined($white_y) || $white_y <= 0);
 my $m=rgb_to_xyz_matrix_for_gamut($target_gamut);
 return [
  ($m->[0][0]*$r + $m->[0][1]*$g + $m->[0][2]*$b) * $white_y,
  ($m->[1][0]*$r + $m->[1][1]*$g + $m->[1][2]*$b) * $white_y,
  ($m->[2][0]*$r + $m->[2][1]*$g + $m->[2][2]*$b) * $white_y,
 ];
}

sub xyz_to_rgb_inverse_for_gamut {
 my ($target_gamut,$white_y)=@_;
 $white_y=100 if(!defined($white_y) || $white_y <= 0);
 my $inv=matrix3_inverse(rgb_to_xyz_matrix_for_gamut($target_gamut));
 return undef if(!$inv);
 foreach my $row (@{$inv}) {
  foreach my $v (@{$row}) {
   $v/=$white_y;
  }
 }
 return $inv;
}

sub st2084_pq_to_linear {
 my ($signal)=@_;
 return pq_decode_normalized($signal);
}

my %_autocal3d_target_context_cache;
sub autocal3d_target_context_for {
 my ($gamma,$signal_mode)=@_;
 $gamma=lc($gamma||"bt1886");
 $gamma="2.4" if($gamma ne "bt1886" && $gamma ne "2.2"
  && $gamma ne "2.4" && $gamma ne "srgb" && $gamma ne "st2084"
  && $gamma ne "hlg");
 $signal_mode=lc($signal_mode||(($gamma eq "st2084") ? "hdr10" : "sdr"));
 $signal_mode="hlg" if($signal_mode ne "sdr" && $signal_mode ne "hdr10"
  && $signal_mode ne "hlg" && $signal_mode ne "dv");
 my $key=join("|",$gamma,$signal_mode);
 $_autocal3d_target_context_cache{$key}=calibration_target_context({
  caller_policy=>"autocal_3d",target_gamma=>$gamma,
  signal_mode=>$signal_mode,sdr_signal_peak=>100,
 }) if(!exists($_autocal3d_target_context_cache{$key}));
 return $_autocal3d_target_context_cache{$key};
}

sub target_gamma_linear {
 my ($signal,$gamma,$context)=@_;
 $context=autocal3d_target_context_for($gamma) if(ref($context) ne "HASH");
 return target_linear_for_context(
  $context,$signal);
}

sub target_relative_luminance {
 my ($signal,$gamma,$white_y,$black_y,$context)=@_;
 $context=autocal3d_target_context_for($gamma) if(ref($context) ne "HASH");
 return target_relative_luminance_for_context(
  $context,$signal,$white_y,$black_y);
}

sub target_rgb_to_xyz {
 my ($r,$g,$b,$gamma,$white_y,$black,$target_gamut,$target_context)=@_;
 $white_y=100 if(!defined($white_y) || $white_y <= 0);
 $gamma=lc($gamma||"bt1886");
 $target_gamut=sanitize_target_gamut($target_gamut);
 if($gamma eq "bt1886") {
  $black=[0,0,0] if(ref($black) ne "ARRAY");
  my $black_y=$black->[1] || 0;
  my $range=$white_y-$black_y;
  $range=$white_y if($range <= 1e-9);
  my $lr=target_relative_luminance($r,$gamma,$white_y,$black_y,$target_context);
  my $lg=target_relative_luminance($g,$gamma,$white_y,$black_y,$target_context);
  my $lb=target_relative_luminance($b,$gamma,$white_y,$black_y,$target_context);
  return vec_add($black,rgb_to_xyz_for_gamut($target_gamut,$lr,$lg,$lb,$range));
 }
 my $lr=target_gamma_linear($r,$gamma,$target_context);
 my $lg=target_gamma_linear($g,$gamma,$target_context);
 my $lb=target_gamma_linear($b,$gamma,$target_context);
 return rgb_to_xyz_for_gamut($target_gamut,$lr,$lg,$lb,$white_y);
}

sub interpolate_vec_by_level {
 my ($samples,$level)=@_;
 return [0,0,0] if(ref($samples) ne "HASH");
 my @levels=sort { $a <=> $b } map { $_+0 } keys %{$samples};
 return [0,0,0] if(!@levels);
 return $samples->{$levels[0]} if($level <= $levels[0]);
 return $samples->{$levels[$#levels]} if($level >= $levels[$#levels]);
 for(my $i=1;$i<@levels;$i++) {
  next if($level > $levels[$i]);
  my $l0=$levels[$i-1]; my $l1=$levels[$i];
  my $t=($level-$l0)/($l1-$l0);
  return vec_add(vec_scale($samples->{$l0},1-$t),vec_scale($samples->{$l1},$t));
 }
 return $samples->{$levels[$#levels]};
}

sub channel_inverse_level {
 my ($model,$kind,$linear)=@_;
 $linear=clamp($linear,0,1);
 my $peak=$model->{"peak_y"}{$kind} || 1;
 my @levels=ramp_levels();
 my @curve;
 foreach my $level (@levels) {
  my $y=0;
  if($level == 0) {
   $y=0;
  } else {
   my $v=$model->{"contrib"}{$kind}{$level} || [0,0,0];
   $y=($v->[1] || 0)/$peak;
  }
  $y=0 if($y < 0);
  push @curve,{ level=>$level, y=>$y };
 }
 for(my $i=1;$i<@curve;$i++) {
  next if($linear > $curve[$i]{y});
  my $y0=$curve[$i-1]{y}; my $y1=$curve[$i]{y};
  my $l0=$curve[$i-1]{level}; my $l1=$curve[$i]{level};
  return $l1 if(abs($y1-$y0) < 1e-9);
  return $l0 + (($linear-$y0)/($y1-$y0))*($l1-$l0);
 }
 return 100;
}

sub matrix_for_level {
 my ($model,$level)=@_;
 my $black=$model->{"black"} || [0,0,0];
 $model->{"target_context"}=autocal3d_target_context_for(
  $model->{"target_gamma"},$model->{"signal_mode"})
  if(ref($model->{"target_context"}) ne "HASH");
 my $lin=target_relative_luminance_for_context(
  $model->{"target_context"},$level/100,$model->{"white_y"},$black->[1]||0);
 $lin=1 if($lin <= 1e-9);
 my @cols;
 foreach my $kind (qw(red green blue)) {
  my $v=interpolate_vec_by_level($model->{"contrib"}{$kind},$level);
  push @cols,vec_scale($v,1/$lin);
 }
 return matrix_from_columns($cols[0],$cols[1],$cols[2]);
}

# Bounded, request-wide solver state. Cube generation can visit 274,625 nodes,
# but each coordinate has only one transfer value and each solve-seed request
# has only three response curves plus one level matrix per possible maximum
# index. Preparing those once keeps policy/setup work outside the hot loop and
# mirrors src/lut_solver/pgen_lut_solve.c exactly.
sub _prepare_lut_solver_state {
 my ($model,$size)=@_;
 $size=17 if(!defined($size) || $size < 2);
 my $gamma=lc($model->{"target_gamma"}||"bt1886");
 my $black=$model->{"black"} || [0,0,0];
 my $node_white=$model->{"chromatic_white_y"} || $model->{"white_y"};
 $node_white=100 if(!defined($node_white) || $node_white <= 0);
 $model->{"target_context"}=autocal3d_target_context_for(
  $model->{"target_gamma"},$model->{"signal_mode"})
  if(ref($model->{"target_context"}) ne "HASH");
 my $state={
  size=>$size,
  target_grid=>[],
  seed_grid=>[],
  channel_curves=>{},
  level_inverse=>[],
  counts=>{
   transfer_evals=>0,channel_curves=>0,curve_points=>0,
   level_matrices=>0,prepared_level_inversions=>0,
  },
 };
 for my $i (0..$size-1) {
  my $signal=$i/($size-1);
  $state->{"counts"}{"transfer_evals"}++;
  $state->{"target_grid"}[$i]=($gamma eq "bt1886")
   ? target_relative_luminance_for_context(
      $model->{"target_context"},$signal,$node_white,$black->[1]||0)
   : target_linear_for_context($model->{"target_context"},$signal);
 }
 if($model->{"gamut_drive_matrix"}) {
  for my $i (0..$size-1) {
   $state->{"counts"}{"transfer_evals"}++;
   $state->{"seed_grid"}[$i]=target_gamma_linear(
    $i/($size-1),$model->{"target_gamma"},$model->{"target_context"});
  }
  return $state;
 }

 my @levels=ramp_levels();
 foreach my $kind (qw(red green blue)) {
  my $peak=$model->{"peak_y"}{$kind} || 1;
  my @curve;
  $state->{"counts"}{"channel_curves"}++;
  foreach my $level (@levels) {
   my $y=0;
   $state->{"counts"}{"curve_points"}++;
   if($level != 0) {
    my $v=$model->{"contrib"}{$kind}{$level} || [0,0,0];
    $y=($v->[1] || 0)/$peak;
   }
   $y=0 if($y < 0);
   push @curve,$y;
  }
  $state->{"channel_curves"}{$kind}=\@curve;
 }
 for my $i (0..$size-1) {
  my $level=100*$i/($size-1);
  $state->{"counts"}{"transfer_evals"}++;
  $state->{"counts"}{"level_matrices"}++;
  my $matrix=matrix_for_level($model,$level);
  $state->{"counts"}{"prepared_level_inversions"}++;
  $state->{"level_inverse"}[$i]=matrix3_inverse($matrix) || $model->{"peak_inverse"};
 }
 return $state;
}

sub _prepared_channel_inverse_level {
 my ($state,$kind,$linear)=@_;
 $linear=clamp($linear,0,1);
 my @levels=ramp_levels();
 my $curve=$state->{"channel_curves"}{$kind};
 for(my $i=1;$i<@levels;$i++) {
  next if($linear > $curve->[$i]);
  my $y0=$curve->[$i-1]; my $y1=$curve->[$i];
  my $l0=$levels[$i-1]; my $l1=$levels[$i];
  return $l1 if(abs($y1-$y0) < 1e-9);
  return $l0 + (($linear-$y0)/($y1-$y0))*($l1-$l0);
 }
 return 100;
}

sub _prepared_target_xyz_for_node {
 my ($model,$state,$ri,$gi,$bi)=@_;
 my $size=$state->{"size"};
 if($ri==$gi && $gi==$bi && ref($model->{"white_axis"}) eq "HASH") {
  return interpolate_vec_by_level($model->{"white_axis"},($ri/($size-1))*100);
 }
 my $white_y=$model->{"chromatic_white_y"} || $model->{"white_y"};
 $white_y=100 if(!defined($white_y) || $white_y <= 0);
 my $gamma=lc($model->{"target_gamma"}||"bt1886");
 my $grid=$state->{"target_grid"};
 if($gamma eq "bt1886") {
  my $black=$model->{"black"} || [0,0,0];
  my $range=$white_y-($black->[1]||0);
  $range=$white_y if($range <= 1e-9);
  return vec_add($black,rgb_to_xyz_for_gamut($model->{"target_gamut"},
   $grid->[$ri],$grid->[$gi],$grid->[$bi],$range));
 }
 return rgb_to_xyz_for_gamut($model->{"target_gamut"},
  $grid->[$ri],$grid->[$gi],$grid->[$bi],$white_y);
}

sub target_xyz_for_node {
 my ($model,$ri,$gi,$bi,$size)=@_;
 my $r=$ri/($size-1);
 my $g=$gi/($size-1);
 my $b=$bi/($size-1);
 if($ri==$gi && $gi==$bi && ref($model->{"white_axis"}) eq "HASH") {
  return interpolate_vec_by_level($model->{"white_axis"},$r*100);
 }
 # Chromatic nodes reference the additive primary white (WRGB self-detection);
 # see model_from_readings. Falls back to white_y on additive displays.
 my $cw=$model->{"chromatic_white_y"} || $model->{"white_y"};
 return target_rgb_to_xyz($r,$g,$b,$model->{"target_gamma"},$cw,
  $model->{"black"},$model->{"target_gamut"},$model->{"target_context"});
}

sub post_check_target_xyz {
	 my ($step,$white_y,$target_gamma,$black,$target_gamut,$chromatic_white_y,$target_context)=@_;
	 $white_y=100 if(!defined($white_y) || $white_y <= 0);
	 # Chromatic patches score against the additive primary white (WRGB
	 # self-detection); neutral patches keep white_y. Mirrors target_xyz_for_node
	 # so the post-check dE matches what the cube actually calibrated to.
	 $chromatic_white_y=$white_y if(!defined($chromatic_white_y) || $chromatic_white_y <= 0);
	 my $pick=sub { my ($r,$g,$b)=@_; return ($r==$g && $g==$b) ? $white_y : $chromatic_white_y; };
	 $target_gamma||="bt1886";
	 $target_context=autocal3d_target_context_for($target_gamma)
	  if(ref($target_context) ne "HASH");
	 $target_gamut=sanitize_target_gamut($target_gamut);
	 my $gamma=lc($target_gamma);
	 my ($r,$g,$b)=(0,0,0);
	 if($gamma eq "bt1886" && (defined($step->{"signal_r_pct"}) || defined($step->{"signal_g_pct"}) || defined($step->{"signal_b_pct"}))) {
	  my ($rr,$gg,$bb)=(($step->{"signal_r_pct"}||0)/100,($step->{"signal_g_pct"}||0)/100,($step->{"signal_b_pct"}||0)/100);
	  return target_rgb_to_xyz($rr,$gg,$bb,$target_gamma,
	   $pick->($rr,$gg,$bb),$black,$target_gamut,$target_context);
	 } elsif(defined($step->{"target_linear_r"}) && defined($step->{"target_linear_g"}) && defined($step->{"target_linear_b"})) {
	  $r=clamp($step->{"target_linear_r"}+0,0,1);
	  $g=clamp($step->{"target_linear_g"}+0,0,1);
	  $b=clamp($step->{"target_linear_b"}+0,0,1);
	  return rgb_to_xyz_for_gamut($target_gamut,$r,$g,$b,$pick->($r,$g,$b));
	 } elsif(($step->{"name"}||"") =~ /^Sat\s+([A-Za-z]+)\s+([0-9.]+)%/) {
	  my $color=lc($1);
	  my $sat=clamp(($2+0)/100,0,1);
	  $r=($color eq "red" || $color eq "magenta" || $color eq "yellow") ? $sat : 0;
	  $g=($color eq "green" || $color eq "cyan" || $color eq "yellow") ? $sat : 0;
	  $b=($color eq "blue" || $color eq "cyan" || $color eq "magenta") ? $sat : 0;
	 } else {
	  $r=($step->{"signal_r_pct"}||0)/100;
	  $g=($step->{"signal_g_pct"}||0)/100;
	  $b=($step->{"signal_b_pct"}||0)/100;
	 }
 return target_rgb_to_xyz($r,$g,$b,$target_gamma,
  $pick->($r,$g,$b),$black,$target_gamut,$target_context);
}

sub summarize_post_check {
 my $readings=shift;
 $readings=[] if(ref($readings) ne "ARRAY");
 my @rows=grep { ref($_) eq "HASH" && defined($_->{"delta_e_2000"}) } @{$readings};
 my @unscored=grep { ref($_) eq "HASH" && !defined($_->{"delta_e_2000"}) } @{$readings};
 return { count => 0, unscored_count => scalar(@unscored) } if(!@rows);
 my $sum=0;
 my $max=$rows[0];
 foreach my $row (@rows) {
  $sum+=$row->{"delta_e_2000"};
  $max=$row if($row->{"delta_e_2000"} > $max->{"delta_e_2000"});
 }
 return {
  count => scalar(@rows),
  unscored_count => scalar(@unscored),
  mean_delta_e_2000 => $sum/@rows,
  max_delta_e_2000 => $max->{"delta_e_2000"},
  max_name => $max->{"name"}||"",
 };
}

sub solve_output_rgb {
 my ($model,$target,$ri,$gi,$bi,$size,$prepared)=@_;
 my $black=$model->{"black"} || [0,0,0];
 my $delta=vec_sub($target,$black);
 my $max_index=(($ri>$gi?$ri:$gi)>$bi ? ($ri>$gi?$ri:$gi) : $bi);
 my $inv;
 if(ref($prepared) eq "HASH") {
  $inv=$prepared->{"level_inverse"}[$max_index];
 } else {
  my $node_peak=100*$max_index/($size-1);
  my $m=matrix_for_level($model,$node_peak);
  $inv=matrix3_inverse($m) || $model->{"peak_inverse"};
 }
 my $lin=matrix3_vector_multiply($inv,$delta);
 my @pct;
 foreach my $idx (0..2) {
  my $kind=(qw(red green blue))[$idx];
  push @pct,(ref($prepared) eq "HASH")
   ? _prepared_channel_inverse_level($prepared,$kind,clamp($lin->[$idx],0,1))
   : channel_inverse_level($model,$kind,clamp($lin->[$idx],0,1));
 }
 my $max=$pct[0];
 $max=$pct[1] if($pct[1] > $max);
 $max=$pct[2] if($pct[2] > $max);
 if($max > 100) {
  @pct=map { $_*(100/$max) } @pct;
 }
 @pct=map { clamp($_,0,100) } @pct;
 return \@pct;
}

sub drift_matrix_at {
 my ($start,$end,$fraction)=@_;
 $fraction=clamp($fraction,0,1);
 my @cols;
 foreach my $kind (qw(red green blue)) {
  my $s=$start->{$kind} || [0,0,0];
  my $e=$end->{$kind} || $s;
  push @cols,vec_add(vec_scale($s,1-$fraction),vec_scale($e,$fraction));
 }
 return matrix_from_columns($cols[0],$cols[1],$cols[2]);
}

sub apply_drift_correction {
 my ($xyz,$black,$read_time,$drift)=@_;
 return $xyz if(ref($drift) ne "HASH" || !$drift->{"enabled"});
 my $start_t=$drift->{"start_time"} || 0;
 my $end_t=$drift->{"end_time"} || $start_t;
 return $xyz if($end_t <= $start_t);
 my $f=($read_time-$start_t)/($end_t-$start_t);
 my $current=drift_matrix_at($drift->{"start"},$drift->{"end"},$f);
 my $start=drift_matrix_at($drift->{"start"},$drift->{"start"},0);
 my $inv_current=matrix3_inverse($current);
 return $xyz if(!$inv_current);
 my $relative=vec_sub($xyz,$black);
 my $corrected=matrix3_vector_multiply(matrix3_multiply($start,$inv_current),$relative);
 return vec_add($black,$corrected);
}

# Multi-anchor WRGB drift (volume profiles: lattice / skeleton / hybrid).
# Anchors are black-subtracted primary columns {time, red, green, blue, white}
# taken periodically during profiling. Each profile XYZ is mapped back to the
# first-anchor epoch via the first-anchor matrix times inv(interpolated matrix
# at the sample's read time). Mirrors the ramp start/end path, with multiple
# mid-run re-anchors so long cube profiles stay referenced to t0.
sub volume_drift_primary_hash {
 my ($anchor)=@_;
 return undef if(ref($anchor) ne "HASH");
 return {
  red => $anchor->{"red"}||[0,0,0],
  green => $anchor->{"green"}||[0,0,0],
  blue => $anchor->{"blue"}||[0,0,0],
 };
}

sub volume_drift_bracketing {
 my ($anchors,$read_time)=@_;
 return (undef,undef,0) if(ref($anchors) ne "ARRAY" || !@{$anchors});
 my @a=sort { ($a->{"time"}||0) <=> ($b->{"time"}||0) } @{$anchors};
 return ($a[0],$a[0],0) if(@a == 1);
 return ($a[0],$a[0],0) if($read_time <= ($a[0]{"time"}||0));
 return ($a[$#a],$a[$#a],0) if($read_time >= ($a[$#a]{"time"}||0));
 for(my $i=0;$i<@a-1;$i++) {
  my $t0=$a[$i]{"time"}||0;
  my $t1=$a[$i+1]{"time"}||0;
  next if($read_time > $t1);
  my $span=$t1-$t0;
  my $f=($span > 1e-9) ? (($read_time-$t0)/$span) : 0;
  $f=0 if($f < 0); $f=1 if($f > 1);
  return ($a[$i],$a[$i+1],$f);
 }
 return ($a[$#a],$a[$#a],0);
}

sub apply_volume_drift_correction {
 my ($xyz,$black,$read_time,$anchors)=@_;
 return $xyz if(ref($xyz) ne "ARRAY");
 return $xyz if(ref($anchors) ne "ARRAY" || @{$anchors} < 2);
 $black=[0,0,0] if(ref($black) ne "ARRAY");
 my $ref=volume_drift_primary_hash($anchors->[0]);
 my ($a,$b,$f)=volume_drift_bracketing($anchors,$read_time);
 return $xyz if(!$ref || !$a || !$b);
 my $current=drift_matrix_at(volume_drift_primary_hash($a),volume_drift_primary_hash($b),$f);
 my $start=drift_matrix_at($ref,$ref,0);
 my $inv_current=matrix3_inverse($current);
 return $xyz if(!$inv_current || !$start);
 my $relative=vec_sub($xyz,$black);
 my $corrected=matrix3_vector_multiply(matrix3_multiply($start,$inv_current),$relative);
 return vec_add($black,$corrected);
}

sub reading_set_xyz {
 my ($reading,$xyz)=@_;
 return if(ref($reading) ne "HASH" || ref($xyz) ne "ARRAY");
 $reading->{"X"}=$xyz->[0]+0;
 $reading->{"Y"}=$xyz->[1]+0;
 $reading->{"Z"}=$xyz->[2]+0;
 $reading->{"luminance"}=$xyz->[1]+0 if(exists $reading->{"luminance"} || defined($reading->{"Y"}));
}

# Two reads of the same 100% patch agree when luminance and chromaticity are
# both close. Panel drift between reads is a few percent at most, so anything
# beyond these limits is a bad read (a stale patch, or a read that straddled a
# meter reconnect), not drift.
sub drift_anchor_reads_agree {
 my ($a,$b,$y_tol,$xy_tol)=@_;
 return 0 if(ref($a) ne "ARRAY" || ref($b) ne "ARRAY");
 my ($ya,$yb)=(($a->[1]||0)+0,($b->[1]||0)+0);
 return 0 if($ya <= 0 || $yb <= 0);
 my $hi=($ya > $yb) ? $ya : $yb;
 return 0 if(abs($ya-$yb)/$hi > $y_tol);
 my $sa=($a->[0]||0)+$ya+($a->[2]||0);
 my $sb=($b->[0]||0)+$yb+($b->[2]||0);
 return 0 if($sa <= 0 || $sb <= 0);
 my $dx=$a->[0]/$sa-$b->[0]/$sb;
 my $dy=$ya/$sa-$yb/$sb;
 return (sqrt($dx*$dx+$dy*$dy) <= $xy_tol) ? 1 : 0;
}

sub read_drift_anchor_patch {
 my ($config,$state,$kind,$label,$note)=@_;
 die "cancelled\n" if(cancelled());
 my $step=patch_step($kind,100,"drift_anchor",$config);
 $state->{"phase"}="drift_anchor";
 $state->{"current_name"}=($label||"Drift anchor")." ".uc(substr($kind,0,1));
 $state->{"message"}="WRGB drift re-anchor - ".($note||"reading")." ".$kind;
 write_state($state);
 my ($reading,$error)=read_step($config,$step,$state);
 die "Drift anchor $kind failed: $error\n" if($error);
 my $xyz=reading_xyz($reading);
 die "Drift anchor $kind returned no XYZ\n" if(!$xyz);
 return $xyz;
}

# Capture one WRGB 100% drift anchor (black-subtracted primaries).
# Every anchor read is checked before it is used, because one wrong primary
# skews the drift matrix for every profile reading. Later anchors are compared
# with the previous accepted anchor. The first anchor has nothing to compare
# with and every reading is mapped back to it, so its patches are read twice.
# A patch that disagrees is read again until two reads agree; if none do, the
# anchor is rejected as unstable.
sub capture_volume_drift_anchor {
 my ($config,$state,$black,$label,$previous)=@_;
 $black=[0,0,0] if(ref($black) ne "ARRAY");
 my $max_rereads=3;
 my %raw;
 foreach my $kind (qw(white red green blue)) {
  $raw{$kind}=read_drift_anchor_patch($config,$state,$kind,$label);
 }
 my %prev;
 if(ref($previous) eq "HASH") {
  $prev{"white"}=$previous->{"white"} if(ref($previous->{"white"}) eq "ARRAY");
  foreach my $kind (qw(red green blue)) {
   $prev{$kind}=vec_add($previous->{$kind},$black) if(ref($previous->{$kind}) eq "ARRAY");
  }
 }
 foreach my $kind (qw(white red green blue)) {
  my @reads=($raw{$kind});
  my $accepted;
  if($prev{$kind}) {
   # Against the previous anchor: real drift over one interval stays well
   # inside these limits.
   $accepted=$raw{$kind} if(drift_anchor_reads_agree($raw{$kind},$prev{$kind},0.12,0.010));
  }
  my $tries=0;
  while(!$accepted && $tries < $max_rereads) {
   $tries++;
   my $again=read_drift_anchor_patch($config,$state,$kind,$label,$prev{$kind} ? "re-reading" : "confirming");
   if($prev{$kind} && drift_anchor_reads_agree($again,$prev{$kind},0.12,0.010)) {
    $accepted=$again;
   } else {
    # Two reads of this anchor that agree with each other: use the later
    # one. With a previous anchor this also accepts a real step change that
    # repeats, instead of rejecting it forever.
    foreach my $earlier (@reads) {
     if(drift_anchor_reads_agree($again,$earlier,0.05,0.005)) { $accepted=$again; last; }
    }
   }
   log_line(sprintf("drift anchor %s %s: read %d Y=%.3f %s",$label||"",$kind,$tries+1,
    $again->[1]||0,$accepted ? "accepted" : "disagrees, reading again"))
    if($prev{$kind} || !$accepted || $tries > 1);
   push @reads,$again;
  }
  die "Drift anchor unstable: $kind 100% gave readings that do not agree (".
   join(", ",map { sprintf("%.2f",$_->[1]||0) } @reads)." cd/m2). Check the meter position and connection, then run again.\n"
   if(!$accepted);
  $raw{$kind}=$accepted;
 }
 my $t=time();
 return {
  time => $t,
  white => $raw{"white"},
  red => vec_sub($raw{"red"},$black),
  green => vec_sub($raw{"green"},$black),
  blue => vec_sub($raw{"blue"},$black),
  white_y => ($raw{"white"}[1]||0)+0,
 };
}

sub apply_volume_drift_to_profile_readings {
 my ($profile_readings,$black,$anchors)=@_;
 return { corrected=>0, anchors=>0 } if(ref($profile_readings) ne "ARRAY");
 return { corrected=>0, anchors=>scalar(@{$anchors||[]}) } if(ref($anchors) ne "ARRAY" || @{$anchors} < 2);
 $black=[0,0,0] if(ref($black) ne "ARRAY");
 my $n=0;
 my $skipped=0;
 foreach my $entry (@{$profile_readings}) {
  next if(ref($entry) ne "HASH");
  my $xyz=reading_xyz($entry->{"reading"});
  if(!$xyz) { $skipped++; next; }
  my $t=$entry->{"read_time"}||time();
  my $c=apply_volume_drift_correction($xyz,$black,$t,$anchors);
  reading_set_xyz($entry->{"reading"},$c);
  $entry->{"drift_corrected"}=1;
  $n++;
 }
 log_line("volume drift correction skipped $skipped unrepresentable readings")
  if($skipped);
 return { corrected=>$n, skipped=>$skipped, anchors=>scalar(@{$anchors}) };
}

sub model_from_readings {
 my ($method,$readings,$config)=@_;
 my $signal_mode=$config->{"signal_mode"}||"sdr";
 my $signal_gamma=sanitize_target_gamma($config->{"target_gamma"},$signal_mode);
 # LG AutoCal solves (matrix/ramp destined for TV upload) run in the LG
 # cal-mode domain: gamma ~2.2 (dpg_calibration_gamma) with the BT.2020
 # container forced below -- the TV linearizes to 2.2 in cal mode and the
 # uploaded identity 3x3 makes the cube's inputs BT.2020. The GENERIC lattice
 # solve (solve_only, any display, export-only) honours the operator's Target
 # Gamma and Target Colorspace selections verbatim instead.
 my $solve_only=(ref($config) eq "HASH" && $config->{"solve_only"}) ? 1 : 0;
 my $target_gamma=$solve_only ? $signal_gamma : dpg_calibration_gamma($config,$signal_mode,$signal_gamma);
 my $target_gamut=sanitize_target_gamut($config->{"target_gamut"},$signal_mode);
 # The LG BT2020_3D_LUT operates on the BT.2020-decoded signal: we upload an
 # IDENTITY 3x3 gamut matrix (lg_bt2020_identity_3x3_payload in pgenerator-lg),
 # so the cube nodes ARE BT.2020 inputs and MUST be solved in the BT.2020
 # container. Solving in P3 treated BT.2020 inputs as P3 and compressed
 # P3-in-BT.2020 content (~72% of BT.2020) down into P3 -> ~Rec.709 sized
 # (undersaturated, per the reference relay capture). P3 is the panel's achievable gamut and the
 # series SCORING target -- NOT the cube's solve domain.
 $target_gamut="bt2020" if(lc($signal_mode) eq "hdr10" && !$solve_only);
 my $target_context=autocal3d_target_context_for($target_gamma,$signal_mode);
 my %by;
 my %invalid;
 my $invalid_count=0;
 foreach my $entry (@{$readings}) {
  next if(ref($entry) ne "HASH");
  my $step=$entry->{"step"} || {};
  my $reading=$entry->{"reading"} || {};
  my $kind=$step->{"kind"} || "";
  my $level=defined($step->{"level"}) ? ($step->{"level"}+0) : undef;
  next if($kind eq "" || !defined($level));
  my $xyz=reading_xyz($reading);
  if(!$xyz) {
   $invalid{$step->{"phase"}||"profile"}{$kind}{$level}=1;
   $invalid_count++;
   next;
  }
  my $phase=$step->{"phase"}||"profile";
  $by{$phase}{$kind}{$level}={ xyz=>$xyz, time=>($entry->{"read_time"}||$reading->{"timestamp"}||time()) };
 }
 # Fail closed on the model anchors: a white/black profile reading that was
 # measured but is not representable must abort the solve, not silently give
 # way to the ideal fallback endpoints below.
 die "Measured profile white reading is not representable - re-measure before solving\n"
  if($invalid{"profile"}{"white"}{100});
 die "Measured profile black reading is not representable - re-measure before solving\n"
  if($invalid{"profile"}{"black"}{0});
 log_line("model_from_readings: dropped $invalid_count unrepresentable readings")
  if($invalid_count);
 my $black=$by{"profile"}{"black"}{0}{xyz} || [0,0,0];
 my $black_y=$black->[1] || 0;
 my $fallback_white=rgb_to_xyz_for_gamut($target_gamut,1,1,1,100);
 my $profile_white=$by{"profile"}{"white"}{100}{xyz} || $fallback_white;
 my $profile_white_y=$profile_white->[1] || 100;
 # Calibration-card Target White / Target Black overrides: anchor the target
 # gamma-curve reference (target_relative_luminance) to the operator's entered
 # white-peak / black-floor instead of the measured profile endpoints. The
 # measured black XYZ and measured white matrix are retained for the physical
 # drift / additive-primary math.
 if(ref($config) eq "HASH") {
  if(defined($config->{"target_white_luminance"}) && !$config->{"target_white_use_measured"} && ($config->{"target_white_luminance"}+0) > 0) {
   $profile_white_y = $config->{"target_white_luminance"}+0;
  }
  if(defined($config->{"target_black_luminance"}) && !$config->{"target_black_use_measured"} && ($config->{"target_black_luminance"}+0) >= 0) {
   $black_y = $config->{"target_black_luminance"}+0;
  }
 }
 my %start; my %end;
 foreach my $kind (qw(white red green blue)) {
  my $sx=$by{"drift_start"}{$kind}{100}{xyz} || $by{"profile"}{$kind}{100}{xyz};
  my $ex=$by{"drift_end"}{$kind}{100}{xyz} || $sx;
  $start{$kind}=vec_sub($sx,$black) if($sx);
  $end{$kind}=vec_sub($ex,$black) if($ex);
 }
 my $drift={
  enabled => ($method eq "ramp" && $by{"drift_end"}{"white"}{100}) ? json_true() : json_false(),
  start => \%start,
  end => \%end,
  start_time => $by{"drift_start"}{"white"}{100}{time} || 0,
  end_time => $by{"drift_end"}{"white"}{100}{time} || 0,
 };
 my %contrib;
 my %white_axis;
 foreach my $level (ramp_levels()) {
  if($level == 0) {
   $white_axis{$level}=$black;
   foreach my $kind (qw(red green blue)) { $contrib{$kind}{$level}=[0,0,0]; }
   next;
  }
  foreach my $kind (qw(red green blue)) {
   my $src=$by{"profile"}{$kind}{$level} || $by{"drift_start"}{$kind}{$level};
   if(!$src && $method eq "matrix") {
    my $peak=$by{"profile"}{$kind}{100};
    my $lin=target_relative_luminance_for_context(
     $target_context,$level/100,$profile_white_y,$black_y);
    $contrib{$kind}{$level}=vec_scale(vec_sub($peak->{xyz},$black),$lin) if($peak);
    next;
   }
   next if(!$src);
   my $xyz=apply_drift_correction($src->{xyz},$black,$src->{time},$drift);
   $contrib{$kind}{$level}=vec_sub($xyz,$black);
  }
  my $wsrc=$by{"profile"}{"white"}{$level} || $by{"drift_start"}{"white"}{$level};
  if($wsrc) {
   $white_axis{$level}=apply_drift_correction($wsrc->{xyz},$black,$wsrc->{time},$drift);
  } elsif($method eq "matrix") {
   my $peak=$by{"profile"}{"white"}{100};
   my $lin=target_relative_luminance_for_context(
    $target_context,$level/100,$profile_white_y,$black_y);
   $white_axis{$level}=vec_add($black,vec_scale(vec_sub($peak->{xyz},$black),$lin)) if($peak);
  } else {
   $white_axis{$level}=vec_add($black,vec_add($contrib{"red"}{$level}||[0,0,0],vec_add($contrib{"green"}{$level}||[0,0,0],$contrib{"blue"}{$level}||[0,0,0])));
  }
 }
 my $white100=$white_axis{100} || $by{"profile"}{"white"}{100}{xyz} || $fallback_white;
 my $white_y=$white100->[1] || 100;
 my $peak_matrix=matrix_for_level({
  method=>$method,
  contrib=>\%contrib,
  target_gamma=>$target_gamma,
  signal_mode=>$signal_mode,
  target_context=>$target_context,
  black=>$black,
  white_y=>$white_y,
 },100);
 my $peak_inverse=matrix3_inverse($peak_matrix);
 $peak_inverse ||= xyz_to_rgb_inverse_for_gamut($target_gamut,$white_y);
 $peak_inverse ||= [
  [ 3.2406/$white_y, -1.5372/$white_y, -0.4986/$white_y ],
  [ -0.9689/$white_y, 1.8758/$white_y, 0.0415/$white_y ],
  [ 0.0557/$white_y, -0.2040/$white_y, 1.0570/$white_y ],
 ];
 my %peak_y;
 foreach my $kind (qw(red green blue)) {
  $peak_y{$kind}=($contrib{$kind}{100} && $contrib{$kind}{100}[1] > 0) ? $contrib{$kind}{100}[1] : 1;
 }
 # Chromatic-node luminance reference (WRGB self-detection).
 # A WRGB OLED forms white largely with a dedicated white sub-pixel, so the
 # measured white (white_y) is brighter than the additive sum of the R+G+B
 # primaries. Chromatic content is produced WITHOUT the white sub-pixel and can
 # only reach that additive sum -- referencing chromatic-node targets to white_y
 # therefore over-drives every sub-saturation node (measured ~1.785x over-target
 # on the C2, the residual positive skew). Reference chromatic targets to the
 # measured additive primary luminance instead. On an additive RGB display white
 # == R+G+B, so add_y == white_y and this is a no-op: the WRGB correction is
 # auto-detected per panel from its own profile, never hardcoded. The neutral
 # axis keeps using white_y (grey IS made with the white sub-pixel).
 my $add_y=0; my $have_primaries=1;
 foreach my $kind (qw(red green blue)) {
  my $py=($contrib{$kind}{100} && $contrib{$kind}{100}[1] > 0) ? $contrib{$kind}{100}[1] : 0;
  $have_primaries=0 if($py <= 0);
  $add_y+=$py;
 }
 my $chromatic_white_y=$white_y;
 my $wrgb_white_ratio=1;
 # WRGB detection is driven by the operator's selected display technology
 # (the CCSS/display_type choice) FIRST: a WRGB WOLED selection forces the
 # chromatic-white compensation ON so an anomalous white read can never
 # silently suppress it (seen on the C1: a half-peak profile white made
 # add_y ~= white_y and the auto-detect turned the compensation off,
 # mis-referencing every chromatic node). A known-additive selection
 # (QD-OLED, LCD, ...) forces it OFF. Only an unknown/empty display_type
 # falls back to the measured auto-detect (>2% white-vs-sum gap).
 # display_type carries the CCSS selection: builtin keys (oled_generic,
 # qdoled, lcd_wled, ...) or ccss_FILENAME / custom_FILENAME for operator
 # CCSS files -- so matching the string covers ANY wrgb/woled-named CCSS.
 # WRGB match takes precedence over the additive tokens.
 my $display_type=lc((ref($config) eq "HASH" ? ($config->{"display_type"}||"") : ""));
 my $wrgb_force="";
 if($display_type eq "oled_generic" || $display_type =~ /woled|wrgb/) {
  $wrgb_force="wrgb";
 } elsif($display_type =~ /qdoled|qd[-_]oled|amoled|rgb[-_]?oled|joled|lcd|crt|plasma|projector/) {
  $wrgb_force="additive";
 }
 my $wrgb_comp_source="auto";
 if($wrgb_force eq "wrgb" && $have_primaries && $add_y > 0) {
  $chromatic_white_y=$add_y;
  $wrgb_white_ratio=$white_y/$add_y;
  $wrgb_comp_source="ccss_forced_wrgb";
 } elsif($wrgb_force eq "additive") {
  $wrgb_comp_source="ccss_forced_additive";
 } elsif($have_primaries && $add_y > 0 && $add_y < $white_y*0.98) {
  # Auto-detect: only correct when the additive sum is meaningfully below
  # the measured white (a >2% gap distinguishes a real white sub-pixel
  # from measurement noise on an additive panel).
  $chromatic_white_y=$add_y;
  $wrgb_white_ratio=$white_y/$add_y;
 }
 my $volume_method=lc((ref($config) eq "HASH" && $config->{"method"}) ? $config->{"method"} : ($method||""));
 my $colour_uses_white=sdr_colour_reaches_white($signal_mode,$volume_method,
  ($wrgb_force eq "wrgb" || ($wrgb_force eq "" && $wrgb_white_ratio > 1.0001)) ? 1 : 0,$chromatic_white_y,$white_y);
 if($colour_uses_white) {
  $chromatic_white_y=$white_y;
  $wrgb_comp_source.="_sdr_white";
 }
 my $neutral_neighborhood_identity=neutral_neighborhood_identity_enabled($config);
 # Export cube with greyscale included: move the neutral axis to the target
 # white. Each grey keeps its luminance step, scaled by the luminance the
 # target white costs at full drive, and chromatic targets use the same scale
 # so colours stay in step with white.
 my $white_retarget=($target_gamut eq "p3dci") ? undef
  : export_white_retarget($config,\%contrib,vec_sub($white100,$black));
 if($white_retarget) {
  my $f=$white_retarget->{"luminance_factor"};
  my $unit=autocal_xy_to_xyz_unit(@{$white_retarget->{"target_xy"}});
  my $black_meas_y=$black->[1]||0;
  foreach my $level (keys %white_axis) {
   next if($level == 0 || ref($white_axis{$level}) ne "ARRAY");
   my $net_y=($white_axis{$level}[1]||0)-$black_meas_y;
   $net_y=0 if($net_y < 0);
   $white_axis{$level}=vec_add($black,vec_scale($unit,$net_y*$f));
  }
  $white_y=$black_meas_y+($white_y-$black_meas_y)*$f;
  $chromatic_white_y*=$f;
 }
 return {
  method => $method,
  signal_mode => $signal_mode,
  target_gamma => $target_gamma,
  target_context => $target_context,
  signal_gamma => $signal_gamma,
  target_gamut => $target_gamut,
  black => $black,
  black_y => $black_y,
  contrib => \%contrib,
  white_axis => \%white_axis,
  white_y => $white_y,
  chromatic_white_y => $chromatic_white_y,
  wrgb_white_ratio => $wrgb_white_ratio,
  wrgb_comp_source => $wrgb_comp_source,
  # Chromatic LUMINANCE compensation in the gamut-matrix cube path
  # (gamut_matrix_output). Default OFF for matrix (2026-07-19 HDR matrix
  # regression: mid-sat CC/sat Y ~0.61x). Default ON for hybrid/skeleton
  # WRGB when addY << white (same mid-sat envelope). Override with
  # lg_autocal_3dlut_chroma_luma_comp=0/1. Hybrid also has a separate
  # inverse-toward-matrix blend (wrgb_mid_sat_matrix_blend).
  wrgb_chroma_luma_comp => wrgb_chroma_luma_comp_enabled(
   $config,$chromatic_white_y,$white_y,
   (ref($config) eq "HASH" ? ($config->{"method"}||$method) : $method)
  ),
  wrgb_chroma_luma_comp_strength => (ref($config) eq "HASH" && defined($config->{"lg_autocal_3dlut_chroma_luma_comp_strength"})
   && ($config->{"lg_autocal_3dlut_chroma_luma_comp_strength"}+0) > 0)
   ? ($config->{"lg_autocal_3dlut_chroma_luma_comp_strength"}+0) : 0.8,
  # Hybrid mid-sat oversat damp: blend measured-inverse toward the white-
  # preserving matrix where W-subpixel engagement peaks (sat ~ 2/3). Default
  # ON for hybrid/skeleton; strength 0.55 is conservative (matrix never
  # oversat; full inverse alone did on C2 hybrid5). Use config method (volume
  # paths call model_from_readings with "matrix" for corner contrib only).
  # Not used when colours keep the measured white (see sdr_colour_reaches_white).
  wrgb_mid_sat_matrix_blend => wrgb_mid_sat_matrix_blend_enabled($config,(ref($config) eq "HASH" ? ($config->{"method"}||$method) : $method),$colour_uses_white),
  wrgb_mid_sat_matrix_blend_strength => (ref($config) eq "HASH" && defined($config->{"lg_autocal_3dlut_mid_sat_blend_strength"})
   && ($config->{"lg_autocal_3dlut_mid_sat_blend_strength"}+0) > 0)
   ? ($config->{"lg_autocal_3dlut_mid_sat_blend_strength"}+0) : 0.55,
  gamut_drive_matrix => build_gamut_drive_matrix(\%contrib,$target_gamut,$signal_mode,$target_gamma,$white_retarget),
  white_retarget => $white_retarget,
  peak_y => \%peak_y,
  peak_inverse => $peak_inverse,
  drift => $drift,
  # Neutral identity: LG AutoCal / dual-LUT keeps greys for 1D DPG. Export /
  # solve_only for Resolve includes greys in the cube unless the operator
  # opts out (include_greyscale=0 / neutral_axis_identity=1).
  neutral_axis_identity => neutral_axis_identity_enabled($config),
  neutral_neighborhood_identity_enabled => json_bool($neutral_neighborhood_identity),
  neutral_axis_source => neutral_axis_source_label($config,$neutral_neighborhood_identity),
 };
}

sub native_rgb_to_xyz_matrix {
 # White-preserving RGB->XYZ built from the MEASURED native primary
 # chromaticities, normalized so RGB(1,1,1) maps to the target white (the
 # greyscale calibration white: D65 unless another white was chosen). Luminance
 # cancels in the downstream gamut matrix.
 # With $white_xy the matrix is normalized to that white instead (the panel's
 # own measured white, for a cube that has to move white itself).
 my ($contrib,$white_xy)=@_;
 my @cols;
 foreach my $kind (qw(red green blue)) {
  my $xyz=$contrib->{$kind}{100};
  return undef if(ref($xyz) ne "ARRAY");
  my $sum=($xyz->[0]||0)+($xyz->[1]||0)+($xyz->[2]||0);
  return undef if($sum <= 0);
  push @cols,autocal_xy_to_xyz_unit($xyz->[0]/$sum,$xyz->[1]/$sum);
 }
 my $m=matrix_from_columns($cols[0],$cols[1],$cols[2]);
 my $inv=matrix3_inverse($m);
 return undef if(!$inv);
 my $w=(ref($white_xy) eq "ARRAY")
  ? autocal_xy_to_xyz_unit($white_xy->[0],$white_xy->[1])
  : autocal_xy_to_xyz_unit(autocal3d_target_white_xy());
 my $scale=matrix3_vector_multiply($inv,$w);
 return matrix_from_columns(vec_scale($cols[0],$scale->[0]),vec_scale($cols[1],$scale->[1]),vec_scale($cols[2],$scale->[2]));
}

sub build_gamut_drive_matrix {
 # Reference-matching cube build: a WHITE-PRESERVING 3x3 gamut matrix mapping the
 # container primaries (BT.2020) onto the panel's MEASURED native primaries,
 # applied in the DPG calibration gamma domain (2.2 for HDR). Decoded from
 # the reference's own C2 cube, out_gamma = M x in_gamma fits to <3 codes RMS and M's
 # rows sum to 1.0 (neutral preserved). Our previous per-node XYZ solve produced
 # a NON-white-preserving matrix (rows summed ~1.08/0.97/0.89) that pushed
 # colours red-up/blue-down as they leave the neutral axis -- the residual
 # saturation-sweep skew. Covers HDR with a numeric calibration gamma and
 # SDR/bt1886 (pure 2.4 power domain, black=0 in target_gamma_linear): the
 # SDR legacy solve showed the same non-white-preserving rows
 # (1.046/0.989/0.981 on a C2) and the matching interior-patch skew
 # (post-cal Blue Sky lin R +7.5%, G -7.3%).
 # $white_retarget (export cubes that include greyscale): the native matrix is
 # normalized to the panel's measured white, so R=G=B is driven to the target
 # white, and the result is scaled so the strongest channel of white stays at
 # full drive.
 my ($contrib,$target_gamut,$signal_mode,$target_gamma,$white_retarget)=@_;
 my $mode=lc($signal_mode||"");
 my $gamma=lc($target_gamma//"");
 if($mode eq "sdr") {
  return undef unless($gamma eq "bt1886" || $gamma eq "2.2" || $gamma eq "2.4");
 } else {
  return undef unless($mode =~ /^(hdr10|hlg|dv)$/);
  return undef unless($gamma eq "2.2" || $gamma eq "2.4");
 }
 my $retarget=(ref($white_retarget) eq "HASH" && ref($white_retarget->{"native_xy"}) eq "ARRAY"
  && ($white_retarget->{"luminance_factor"}||0) > 0) ? 1 : 0;
 my $m_native=native_rgb_to_xyz_matrix($contrib,$retarget ? $white_retarget->{"native_xy"} : undef);
 return undef if(!$m_native);
 my $inv_native=matrix3_inverse($m_native);
 return undef if(!$inv_native);
 my $m_target=rgb_to_xyz_matrix_for_gamut($target_gamut);
 my $m=matrix3_multiply($inv_native,$m_target);
 if($retarget && $m) {
  my $f=$white_retarget->{"luminance_factor"}+0;
  $m=[ map { [ map { $_*$f } @{$_} ] } @{$m} ];
 }
 return $m;
}

sub export_white_retarget {
 # Export cubes that include greyscale have no 1D LUT beside them, so the cube
 # has to bring white and the greys to the target white (D65 unless another
 # white was chosen). Returns the panel's measured white chromaticity and the
 # luminance left once the strongest channel of the target white sits at full
 # drive, or undef when the cube must leave the neutral axis alone (LG Auto
 # Cal, greyscale not included, or a target white the panel cannot reach).
 my ($config,$contrib,$white_net)=@_;
 return undef if(ref($config) ne "HASH" || !$config->{"solve_only"});
 return undef if(neutral_axis_identity_enabled($config));
 return undef if(defined($config->{"export_white_retarget"}) && !($config->{"export_white_retarget"}+0));
 return undef if(sanitize_target_gamut($config->{"target_gamut"}) eq "p3dci");
 return undef if(ref($white_net) ne "ARRAY");
 my $sum=($white_net->[0]||0)+($white_net->[1]||0)+($white_net->[2]||0);
 return undef if($sum <= 0 || ($white_net->[1]||0) <= 0);
 my $native_xy=[$white_net->[0]/$sum,$white_net->[1]/$sum];
 my $m_native=native_rgb_to_xyz_matrix($contrib,$native_xy);
 return undef if(!$m_native);
 my $inv=matrix3_inverse($m_native);
 return undef if(!$inv);
 my ($tx,$ty)=autocal3d_target_white_xy();
 my $drive=matrix3_vector_multiply($inv,autocal_xy_to_xyz_unit($tx,$ty));
 my $max=0;
 foreach my $v (@{$drive}) {
  return undef if(!defined($v) || $v <= 0);
  $max=$v if($v > $max);
 }
 return undef if($max <= 0);
 return {
  native_xy => $native_xy,
  target_xy => [$tx,$ty],
  luminance_factor => 1/$max,
  white_drive => [ map { $_/$max } @{$drive} ],
 };
}

sub gamut_matrix_output {
 # Node output via the white-preserving gamut matrix in the calibration gamma
 # domain. Returns per-channel drive PERCENT (0-100), matching solve_output_rgb.
 my ($model,$ri,$gi,$bi,$size,$prepared)=@_;
 my $M=$model->{"gamut_drive_matrix"};
 my $gamma=$model->{"target_gamma"};
 # bt1886 maps to a pure 2.4 power in target_gamma_linear (black=0), so the
 # inverse must be 2.4 as well or the matrix domain would be asymmetric.
 my $gexp=($gamma eq "2.4" || lc($gamma||"") eq "bt1886") ? 2.4 : 2.2;
 my $lin=(ref($prepared) eq "HASH")
  ? [ map { $prepared->{"seed_grid"}[$_] } ($ri,$gi,$bi) ]
  : [
   target_gamma_linear($ri/($size-1),$gamma,$model->{"target_context"}),
   target_gamma_linear($gi/($size-1),$gamma,$model->{"target_context"}),
   target_gamma_linear($bi/($size-1),$gamma,$model->{"target_context"}),
  ];
 my $out=matrix3_vector_multiply($M,$lin);
 # WRGB chromatic luminance compensation, MID-saturation weighted. The
 # panel's W sub-pixel over-brightens PARTIALLY saturated colors: the
 # neutral axis is DPG-calibrated (no error) and fully saturated colors
 # are made without W (native additive ~= the additive-referenced
 # targets; measured 100% yellow -3%), but interiors engage W partially
 # and measured ~1.3-1.55x over target (C1: CC Yellow +55%, Orange
 # Yellow +53%, Orange +50%). Scale each node's LINEAR output by
 # ratio^(w(sat)*strength) with ratio = chromatic_white_y/white_y
 # (~0.55 C1), sat = (max-min)/max of the node input, and
 # w(sat) = sat^2*(1-sat)*6.75 (0 at both ends, peak 1 at sat=2/3 --
 # rises slowly from neutral so near-neutrals/skin stay untouched).
 # Validated against the measured C1 patches at strength 0.8:
 # CC Yellow 91->57 (tgt ~59), Orange 45->30 (~30), Orange Yellow
 # 67->42 (~44). Equal per-channel scaling preserves chromaticity.
 if($model->{"wrgb_chroma_luma_comp"}) {
  my $wy=$model->{"white_y"}||0;
  my $cw=$model->{"chromatic_white_y"}||0;
  if($wy > 0 && $cw > 0 && $cw < $wy*0.98) {
   my $mx=$ri; $mx=$gi if($gi > $mx); $mx=$bi if($bi > $mx);
   my $mn=$ri; $mn=$gi if($gi < $mn); $mn=$bi if($bi < $mn);
   if($mx > 0 && $mx > $mn) {
    my $sat=($mx-$mn)/$mx;
    my $w=$sat*$sat*(1-$sat)*6.75;
    $w=1 if($w > 1);
    $w=0 if($w < 0);
    my $strength=$model->{"wrgb_chroma_luma_comp_strength"};
    $strength=0.8 if(!defined($strength) || $strength+0 <= 0);
    $strength=$strength+0;
    $strength=1.5 if($strength > 1.5);
    my $scale=($cw/$wy) ** ($w*$strength);
    $out=[ map { $_*$scale } @{$out} ];
   }
  }
 }
 return [ map { (clamp($_,0,1) ** (1.0/$gexp)) * 100 } @{$out} ];
}

# ---- Measured-response forward model + inverse (skeleton / hybrid) ----
# The residual-on-matrix path cannot USE the multi-level primary ramps the
# skeleton measures: the white-preserving matrix assumes each primary follows
# the target gamma (R@25% == 0.25^g * R@100%), but a real panel deviates
# (measured Blue@25% was ~19% off target-gamma luminance on the C2). So hybrid
# scored like matrix. Instead, build a forward model DIRECTLY from the
# measurements -- per-channel primary XYZ interpolated over the measured drive
# levels (no gamma assumption) + the measured volume non-additivity -- and
# INVERT it per LUT node to the target. Neutral axis stays identity (DPG owns
# greyscale). Needs multi-level mono ramps, so it engages for skeleton/hybrid.

sub _fm_ramp_interp {
 my ($arr,$f)=@_;                 # arr: [ [level,xyz], ... ] sorted by level
 my $n=scalar(@{$arr});
 return [0,0,0] if(!$n);
 $f=0 if($f < 0); $f=1 if($f > 1);
 return $arr->[0][1] if($f <= $arr->[0][0]);
 for(my $i=0;$i<$n-1;$i++) {
  my ($l0,$x0)=@{$arr->[$i]}; my ($l1,$x1)=@{$arr->[$i+1]};
  if($f <= $l1) {
   my $t=($l1 > $l0) ? ($f-$l0)/($l1-$l0) : 0;
   return [ map { $x0->[$_]*(1-$t)+$x1->[$_]*$t } (0..2) ];
  }
 }
 return $arr->[$n-1][1];
}
sub fm_additive {
 my ($fm,$dr,$dg,$db)=@_;
 my $R=_fm_ramp_interp($fm->{"ramp"}[0],$dr);
 my $G=_fm_ramp_interp($fm->{"ramp"}[1],$dg);
 my $B=_fm_ramp_interp($fm->{"ramp"}[2],$db);
 my $bl=$fm->{"black"};
 return [ map { $R->[$_]+$G->[$_]+$B->[$_]-2*($bl->[$_]||0) } (0..2) ];
}
# Non-additivity correction at an arbitrary drive. Sparse grid trilinear used
# to DROP missing cell corners without renormalising, which under-reported
# volume non-additivity almost everywhere off the measured lattice and made
# the inverse invent bogus chroma (CIE +x / 25% sat blow-ups). Inverse-distance
# weighting over the actual measured non-additive samples uses every volume
# read and degrades gracefully off-grid.
sub fm_nonadd_corr {
 my ($fm,$dr,$dg,$db)=@_;
 my $pts=$fm->{"nonadd_samples"};
 return [0,0,0] if(ref($pts) ne "ARRAY" || !@{$pts});
 my ($sw,@acc)=(0,0,0,0);
 foreach my $p (@{$pts}) {
  my $f=$p->{"f"}; my $d=$p->{"d"};
  next if(ref($f) ne "ARRAY" || ref($d) ne "ARRAY");
  my $d2=0;
  for my $ch (0..2) {
   my $df=($f->[$ch]||0)-($ch==0?$dr:($ch==1?$dg:$db));
   $d2+=$df*$df;
  }
  if($d2 < 1e-12) { return [ $d->[0], $d->[1], $d->[2] ]; }
  # Power-2 IDW; soft radius keeps far skeleton greys from dominating a local mix.
  my $w=1.0/($d2*$d2 + 1e-8);
  $sw+=$w;
  for my $ch (0..2) { $acc[$ch]+=$w*($d->[$ch]||0); }
 }
 return [0,0,0] if($sw <= 0);
 return [ $acc[0]/$sw, $acc[1]/$sw, $acc[2]/$sw ];
}
sub fm_forward {
 my ($fm,$dr,$dg,$db)=@_;
 my $add=fm_additive($fm,$dr,$dg,$db);
 my $corr=fm_nonadd_corr($fm,$dr,$dg,$db);
 return [ $add->[0]+$corr->[0], $add->[1]+$corr->[1], $add->[2]+$corr->[2] ];
}
sub build_measured_forward_model {
 my ($model,$nodes,$config)=@_;
 return undef if(ref($nodes) ne "ARRAY" || !@{$nodes});
 my $black=$model->{"black"}||[0,0,0];
 my $mono_thr=0.08;
 my @ramp_h=({},{},{});           # ch -> { level(frac) => xyz }
 foreach my $n (@{$nodes}) {
  my @f=($n->{"fr"},$n->{"fg"},$n->{"fb"});
  my $xyz=$n->{"xyz"}; next if(ref($xyz) ne "ARRAY");
  my ($hot,$dom)=(0,-1);
  for my $ch (0..2) { if($f[$ch] > $mono_thr) { $hot++; $dom=$ch; } }
  $ramp_h[$dom]{sprintf("%.4f",$f[$dom])}=$xyz if($hot==1);
 }
 my @ramp;
 for my $ch (0..2) {
  $ramp_h[$ch]{"0.0000"}=$black unless(exists $ramp_h[$ch]{"0.0000"});
  return undef if(scalar(keys %{$ramp_h[$ch]}) < 4);   # need a real ramp
  my @lv=sort { $a <=> $b } map { $_+0 } keys %{$ramp_h[$ch]};
  $ramp[$ch]=[ map { [ $_, $ramp_h[$ch]{sprintf("%.4f",$_)} ] } @lv ];
 }
 my $fm={ black=>$black, ramp=>\@ramp, nonadd_samples=>[], ramp_levels=>scalar(@{$ramp[0]}) };
 # Volume non-additivity samples: measured - additive at every profiled node.
 # Pure mono ramps are already in the additive model (nonadd ~0); still store
 # mixed / grey / secondary nodes so volume reads actually shape the inverse.
 my ($na_sum,$na_n)=(0,0);
 foreach my $n (@{$nodes}) {
  my @f=($n->{"fr"},$n->{"fg"},$n->{"fb"});
  my $xyz=$n->{"xyz"}; next if(ref($xyz) ne "ARRAY");
  my $add=fm_additive($fm,@f);
  my $d=vec_sub($xyz,$add);
  my $mag2=($d->[0]**2+$d->[1]**2+$d->[2]**2);
  # Single-primary nodes are already exact in the ramps, so their residual is
  # ~0. They still have to be samples: without them the correction measured on
  # colour mixes spread onto the pure primaries, the model promised light the
  # panel does not make there, and the cube came out too dim (C1 SDR: 100%
  # blue -20%, red -10%).
  push @{$fm->{"nonadd_samples"}},{ f=>[$f[0],$f[1],$f[2]], d=>$d };
  my ($hot)=(0);
  for my $ch (0..2) { $hot++ if($f[$ch] > $mono_thr); }
  next if($hot <= 1 && $mag2 < 0.05);
  $na_sum+=$mag2; $na_n++;
 }
 $fm->{"nonadd_rms"}=$na_n ? sqrt($na_sum/$na_n) : 0;
 $fm->{"vol_axis_levels"}=$na_n;
 $fm->{"nonadd_count"}=$na_n;
 return $fm;
}
# Invert the measured forward model to hit $target, seeded from the matrix
# baseline drive. Levenberg-Marquardt + keep-best: never worse (under the
# model) than the matrix seed. Returns per-channel drive percent (0..100).
sub _fm_err {
 my ($fm,$target,$d)=@_;
 my $f=fm_forward($fm,$d->[0],$d->[1],$d->[2]);
 my $e=vec_sub($target,$f);
 return ($e, sqrt($e->[0]**2+$e->[1]**2+$e->[2]**2));
}
sub fm_invert {
 my ($fm,$model,$target,$seed_pct)=@_;
 my @best=map { my $v=($seed_pct->[$_]||0)/100; $v<0?0:($v>1?1:$v) } (0..2);
 my $h=0.015;
 my ($best_err,$best_e)=_fm_err($fm,$target,\@best);
 my $lambda=1e-2;
 # More iterations than the original 10: multi-level ramps are smooth but the
 # non-add IDW field is not perfectly quadratic; LM needs room to settle.
 for(my $iter=0;$iter<18;$iter++) {
  last if($best_e < 2e-4);
  my @cols;
  for my $ch (0..2) {
   my @dp=@best; my @dm=@best;
   $dp[$ch]=$best[$ch]+$h; $dp[$ch]=1 if($dp[$ch] > 1);
   $dm[$ch]=$best[$ch]-$h; $dm[$ch]=0 if($dm[$ch] < 0);
   my $span=$dp[$ch]-$dm[$ch]; $span=$h if($span <= 0);
   my $fp=fm_forward($fm,$dp[0],$dp[1],$dp[2]);
   my $fn=fm_forward($fm,$dm[0],$dm[1],$dm[2]);
   $cols[$ch]=[ ($fp->[0]-$fn->[0])/$span, ($fp->[1]-$fn->[1])/$span, ($fp->[2]-$fn->[2])/$span ];
  }
  my @JtJ; my @Jte=(0,0,0);
  for my $a (0..2) {
   for my $bcol (0..2) {
    my $s=0; for my $row (0..2) { $s+=$cols[$a][$row]*$cols[$bcol][$row]; }
    $JtJ[$a][$bcol]=$s;
   }
   my $s=0; for my $row (0..2) { $s+=$cols[$a][$row]*$best_err->[$row]; }
   $Jte[$a]=$s;
  }
  my $improved=0;
  for(my $try=0;$try<6;$try++) {
   my $M=[ map { my $a=$_; [ map { my $bcol=$_; $JtJ[$a][$bcol] + ($a==$bcol ? $lambda*($JtJ[$a][$a]||1e-9) : 0) } (0..2) ] } (0..2) ];
   my $inv=matrix3_inverse($M);
   if($inv) {
    my $step=matrix3_vector_multiply($inv,\@Jte);
    # Cap single-step size so a singular Jacobian cannot leap to a desat corner.
    my $sn=sqrt(($step->[0]||0)**2+($step->[1]||0)**2+($step->[2]||0)**2);
    if($sn > 0.25) { my $s=0.25/$sn; $step=[ map { $_*$s } @{$step} ]; }
    my @trial=map { my $v=$best[$_]+$step->[$_]; $v<0?0:($v>1?1:$v) } (0..2);
    my ($te,$tn)=_fm_err($fm,$target,\@trial);
    if($tn < $best_e) {
     @best=@trial; $best_err=$te; $best_e=$tn;
     $lambda*=0.5; $lambda=1e-6 if($lambda < 1e-6); $improved=1; last;
    }
   }
   $lambda*=4;
  }
  last if(!$improved);
 }
 return [ $best[0]*100, $best[1]*100, $best[2]*100 ];
}

# Target for the measured-response inverse. MUST match post-check /
# residual targets (target_xyz_for_node): neutrals use white_y / white_axis,
# chromatic nodes use chromatic_white_y (WRGB additive ceiling). Chasing a
# different white than verification is how hybrid "won" offline on the wrong
# target and lost on-panel sat sweeps.
sub fm_target_for_node {
 my ($model,$ri,$gi,$bi,$size,$prepared)=@_;
 return _prepared_target_xyz_for_node($model,$prepared,$ri,$gi,$bi)
  if(ref($prepared) eq "HASH");
 return target_xyz_for_node($model,$ri,$gi,$bi,$size);
}
sub node_output_pct {
 my ($model,$r,$g,$b,$size,$prepared)=@_;
 my $neutral=neutral_identity_output($model,$r,$g,$b,$size);
 if($neutral) {
  my $balanced=grey_neighbour_output($model,$r,$g,$b,$size,$prepared);
  return $balanced || $neutral;
 }
 my $fm=$model->{"forward_model"};
 if(ref($fm) eq "HASH") {
  my $target=fm_target_for_node($model,$r,$g,$b,$size,$prepared);
  my $seed=$model->{"gamut_drive_matrix"}
   ? gamut_matrix_output($model,$r,$g,$b,$size,$prepared)
   : solve_output_rgb($model,$target,$r,$g,$b,$size,$prepared);
  my $inv=fm_invert($fm,$model,$target,$seed);
  my $den=$size-1; $den=1 if($den < 1);
  my @f=($r/$den,$g/$den,$b/$den);
  my $mx=$f[0]; $mx=$f[1] if($f[1] > $mx); $mx=$f[2] if($f[2] > $mx);
  my $mn=$f[0]; $mn=$f[1] if($f[1] < $mn); $mn=$f[2] if($f[2] < $mn);
  my $sat=($mx > 1e-9) ? (($mx-$mn)/$mx) : 0;
  # Near-grey: soft-blend matrix seed -> inverse (DPG greys / low-chroma).
  if($sat < 0.12) {
   my $w=($sat <= 0.03) ? 0 : (($sat-0.03)/(0.12-0.03));
   return [ map { $seed->[$_]*(1-$w)+$inv->[$_]*$w } (0..2) ];
  }
  # Mid-sat WRGB damp: pure inverse oversaturates mid-sats on WOLED (W
  # subpixel + hard BT.709 targets). Blend toward white-preserving matrix
  # with the same sat envelope as luma-comp (peak at sat~2/3, 0 at pure
  # primary). Matrix does not oversat; hybrid still owns multi-level axes.
  if($model->{"wrgb_mid_sat_matrix_blend"}) {
   my $env=$sat*$sat*(1-$sat)*6.75;
   $env=1 if($env > 1); $env=0 if($env < 0);
   my $strength=$model->{"wrgb_mid_sat_matrix_blend_strength"};
   $strength=0.55 if(!defined($strength) || $strength+0 <= 0);
   $strength=$strength+0; $strength=1.0 if($strength > 1.0);
   my $w=$env*$strength;
   if($w > 0) {
    return [ map { $inv->[$_]*(1-$w)+$seed->[$_]*$w } (0..2) ];
   }
  }
  return $inv;
 }
 my $out;
 if($model->{"gamut_drive_matrix"}) {
  $out=gamut_matrix_output($model,$r,$g,$b,$size,$prepared);
 } else {
  my $target=(ref($prepared) eq "HASH")
   ? _prepared_target_xyz_for_node($model,$prepared,$r,$g,$b)
   : target_xyz_for_node($model,$r,$g,$b,$size);
  $out=solve_output_rgb($model,$target,$r,$g,$b,$size,$prepared);
 }
 $out=apply_residual_correction($model,$out,$r,$g,$b,$size) if($model->{"residual_grid"});
 return $out;
}

sub _generate_lut_cube_serial {
 my ($model,$size)=@_;
 $size ||= 17;
 my $prepared=_prepare_lut_solver_state($model,$size);
 my @nodes;
 my @u16;
 for(my $r=0;$r<$size;$r++) {
  for(my $g=0;$g<$size;$g++) {
   for(my $b=0;$b<$size;$b++) {
    my $out=node_output_pct($model,$r,$g,$b,$size,$prepared);
    my @v=map { int(clamp($_,0,100)*4095/100+0.5) } @{$out};
    push @u16,@v;
    push @nodes,{ in=>[$r,$g,$b], out_pct=>$out, out_12bit=>\@v } if(@nodes < 16 || ($r==$size-1 && $g==$size-1 && $b==$size-1));
   }
  }
 }
 return (\@u16,\@nodes);
}


# A point one step beside grey on a TV that mixes those points into the greys.
# It used to be left alone, but at low light it covers most pale colours, which
# then missed the gamut correction altogether. Its solved value is used with the
# average change of its group of three taken out, so the greys do not move (see
# PGLutFineTune::balance_grey_neighbours). Undef for grey and next to black.
sub grey_neighbour_output {
 my ($model,$r,$g,$b,$size,$prepared)=@_;
 return undef if(ref($model) ne "HASH" || !$model->{"neutral_neighborhood_identity_enabled"});
 my $k=$r;
 foreach my $v ($g,$b) { $k=$v if($v < $k); }
 my @up=map { $_-$k } ($r,$g,$b);
 my $count=$up[0]+$up[1]+$up[2];
 return undef if($k < 1 || $count < 1 || $count > 2);
 my $free={ %{$model}, neutral_neighborhood_identity_enabled=>0 };
 my $den=$size-1;
 my (@mean,$own);
 foreach my $odd (0..2) {
  my @p=map { $k+(($_ == $odd) == ($count == 1) ? 1 : 0) } (0..2);
  my $out=node_output_pct($free,@p,$size,$prepared);
  $mean[$_]+=($out->[$_]-100*$p[$_]/$den)/3 for(0..2);
  $own=$out if($p[0] == $r && $p[1] == $g && $p[2] == $b);
 }
 return [ map { $own->[$_]-$mean[$_] } (0..2) ];
}

sub neutral_identity_output {
 my ($model,$r,$g,$b,$size)=@_;
 # Export / complete-cube mode: greys are solved like chroma (Resolve, host
 # apps with no separate 1D). LG AutoCal keeps identity for DPG ownership.
 return undef if(ref($model) eq "HASH" && !$model->{"neutral_axis_identity"});
 $size=2 if(!defined($size) || $size < 2);
 my $den=$size-1;
 my $min=$r; $min=$g if($g < $min); $min=$b if($b < $min);
 my $max=$r; $max=$g if($g > $max); $max=$b if($b > $max);
 my $span=$max-$min;
 # Exact diagonal identity when neutral_axis_identity is on (DPG greys).
 # Legacy LG generations also guard a 1-step neighborhood.
 my $adjacent=(ref($model) eq "HASH" && $model->{"neutral_neighborhood_identity_enabled"}) ? 1 : 0;
 if(!$adjacent) {
  return undef if(!($r==$g && $g==$b));
 } else {
  return undef if($span > 1);
 }
 return [
  100*$r/$den,
  100*$g/$den,
  100*$b/$den,
 ];
}

sub _generate_lut_lg_payload_serial {
 my ($model,$size)=@_;
 $size ||= 33;
 my $prepared=_prepare_lut_solver_state($model,$size);
 my @u16;
 for(my $b=0;$b<$size;$b++) {
  for(my $g=0;$g<$size;$g++) {
   for(my $r=0;$r<$size;$r++) {
    my $out=node_output_pct($model,$r,$g,$b,$size,$prepared);
    my @v=map { int(clamp($_,0,100)*4095/100+0.5) } @{$out};
    push @u16,@v;
   }
  }
 }
 return \@u16;
}



# Parallel generate only — each node uses the same node_output_pct as serial, so
# results are bit-identical to single-threaded. Accuracy path (IDW / invert) is
# unchanged; workers only partition independent outer-axis slabs.
sub _lut_gen_workers {
 my ($size)=@_;
 $size=2 if(!defined($size) || $size < 2);
 my $n=1;
 if(open(my $fh,'<',"/proc/cpuinfo")) {
  $n=()= map { 1 } grep { /^processor\s*:/ } <$fh>;
  close($fh);
 }
 $n=1 if($n < 1);
 $n=4 if($n > 4);
 return 1 if($size < 9);
 return $n;
}
sub _lut_node_u16 {
 my ($model,$r,$g,$b,$size,$prepared)=@_;
 my $out=node_output_pct($model,$r,$g,$b,$size,$prepared);
 return map { int(clamp($_,0,100)*4095/100+0.5) } @{$out};
}

# ---- Native batched node solve (src/lut_solver/pgen_lut_solve.c) ----
# The measured-response inverse dominates cube generation, so the helper takes
# the WHOLE per-node solve -- target, seed, LM inverse, blends and quantise --
# for one cube per invocation and hands back the complete u16 vector. Splitting
# out only fm_invert would mean shipping 215k doubles each way as text, which
# costs more in sprintf than the whole-cube helper costs end to end.
# The complete code-for-code parity sweep lives in
# t/lg_3d_lut_native_parity.t. Keep measurements out of this source comment so
# a faster model or a larger fixture cannot make it stale.
#
# It is an OPTIMISATION, never a source of truth. Every failure path logs and
# returns undef so the caller runs the existing Perl cube: a slow cube is
# always correct, a wrong cube never is. Set PGEN_AUTOCAL_LUT_NATIVE=0 to force
# the Perl path (A/B comparison, parity verification).

our $_lut_native_bad=0;
# Why the last request build refused. The block comment above promises that
# every failure path logs; a bare "return undef" deep in the request builder
# cannot, so it records a reason here and _lut_native_u16 logs it. A silent
# refusal costs tens of minutes of Perl solve with nothing to explain it.
our $_lut_native_reason="";

sub _lut_native_refuse {
 $_lut_native_reason=$_[0];
 return undef;
}
our $_lut_native_seq=0;
our %_lut_native_helper_identity;
our %_lut_native_failures;
our @_lut_native_failure_order;
our $_lut_native_success_key="";
our $_lut_native_success_packed="";
our $_lut_native_success_size=0;

sub _lut_native_reset_run_cache {
 %_lut_native_failures=();
 @_lut_native_failure_order=();
 $_lut_native_success_key="";
 $_lut_native_success_packed="";
 $_lut_native_success_size=0;
}

sub _lut_native_helper_build_id {
 my ($path)=@_;
 my @st=stat($path);
 return "missing:$path" if(!@st);
 my $stat_key=join(":",$path,$st[0],$st[1],$st[7],$st[9]);
 return $_lut_native_helper_identity{$stat_key}
  if(exists($_lut_native_helper_identity{$stat_key}));
 my $digest="unreadable";
 if(open(my $fh,"<",$path)) {
  binmode($fh);
  my $sha=Digest::SHA->new(256);
  $sha->addfile($fh);
  close($fh);
  $digest=$sha->hexdigest;
 }
 %_lut_native_helper_identity=($stat_key=>join(":","sha256",$digest));
 return $_lut_native_helper_identity{$stat_key};
}

sub _lut_native_request_key {
 my ($bin,$request)=@_;
 my $canonical=$request;
 $canonical=~s/^order\s+\S+/order canonical/m;
 return sha256_hex(join("\0","PGLUT3D-1",
  _lut_native_helper_build_id($bin),$canonical));
}

sub _lut_native_remember_failure {
 my ($key,$class,$message)=@_;
 if(!exists($_lut_native_failures{$key})) {
  push @_lut_native_failure_order,$key;
  if(@_lut_native_failure_order > 32) {
   my $old=shift @_lut_native_failure_order;
   delete $_lut_native_failures{$old};
  }
 }
 $_lut_native_failures{$key}={ class=>$class,message=>$message };
 log_line($message);
 return undef;
}

sub _lut_native_canonical_pack {
 my ($codes,$size,$order)=@_;
 return pack('S*',@{$codes}) if($order eq "r_slowest");
 my $n2=$size*$size;
 my $packed="";
 for my $r (0..$size-1) {
  for my $g (0..$size-1) {
   for my $b (0..$size-1) {
    my $off=($b*$n2+$g*$size+$r)*3;
    $packed.=pack('S3',@{$codes}[$off..$off+2]);
   }
  }
 }
 return $packed;
}

sub _lut_native_codes_from_canonical {
 my ($packed,$size,$order)=@_;
 return [unpack('S*',$packed)] if($order eq "r_slowest");
 my $n2=$size*$size;
 my @codes;
 for my $b (0..$size-1) {
  for my $g (0..$size-1) {
   for my $r (0..$size-1) {
    my $off=($r*$n2+$g*$size+$b)*6;
    push @codes,unpack('S3',substr($packed,$off,6));
   }
  }
 }
 return \@codes;
}

sub _lut_native_helper {
 my $override=$ENV{"PGEN_AUTOCAL_LUT_NATIVE_BIN"};
 return $override if(defined($override) && $override ne "");
 my $dir=__FILE__;
 $dir =~ s{/[^/]*$}{};
 $dir="." if($dir eq "");
 return "$dir/pgen_lut_solve" if(-x "$dir/pgen_lut_solve");
 return "/usr/bin/pgen_lut_solve";
}

# Wall-clock ceiling for one helper invocation. Measured worst case on the
# appliance is seconds even on the largest supported lattice. These ceilings
# exist to bound a wedged child, not to police a slow one.
sub _lut_native_timeout {
 my ($size)=@_;
 my $override=$ENV{"PGEN_AUTOCAL_LUT_NATIVE_TIMEOUT"};
 return $override+0 if(defined($override) && $override =~ /^\d+$/ && $override+0 > 0);
 $size=17 if(!defined($size) || $size < 2);
 return 60 if($size <= 33);
 return 600;
}

sub _lut_native_enabled {
 my $v=$ENV{"PGEN_AUTOCAL_LUT_NATIVE"};
 return 1 if(!defined($v) || $v eq "");
 return 0 if($v =~ /^\s*(0|no|off|false)\s*$/i);
 return 1;
}

# %.17g is round-trip exact for IEEE-754 binary64; Perl's default
# stringification is %.15g and is not. Never interpolate a model double
# into the request without going through here.
sub _lut_native_num {
 my ($v)=@_;
 $v=0 if(!defined($v));
 $v=$v+0;
 if($v != $v || ($v != 0 && $v*0 != 0)) { $_lut_native_bad=1; return "0"; }
 return sprintf("%.17g",$v);
}

sub _lut_native_vec {
 my ($v)=@_;
 return join(" ",map { _lut_native_num($v->[$_]) } (0..2));
}

sub _lut_native_matrix {
 my ($m)=@_;
 return undef if(ref($m) ne "ARRAY" || scalar(@{$m}) != 3);
 my @out;
 foreach my $row (@{$m}) {
  return undef if(ref($row) ne "ARRAY" || scalar(@{$row}) != 3);
  push @out,map { _lut_native_num($_) } @{$row};
 }
 return join(" ",@out);
}

sub _lut_native_request {
 my ($model,$size,$order)=@_;
 local $_lut_native_bad=0;
 $_lut_native_reason="";
 my $fm=$model->{"forward_model"};
 return _lut_native_refuse("the model carries no forward model") if(ref($fm) ne "HASH");
 my $ramp=$fm->{"ramp"};
 return _lut_native_refuse("the forward-model ramp is not three channels")
  if(ref($ramp) ne "ARRAY" || scalar(@{$ramp}) != 3);
 my $gamma=$model->{"target_gamma"};
 return _lut_native_refuse("the target gamma is not a helper-safe token")
  if(!defined($gamma) || $gamma eq "" || $gamma =~ /\s/ || length($gamma) > 31);
 my $black=(ref($model->{"black"}) eq "ARRAY") ? $model->{"black"} : [0,0,0];
 my $fmb=(ref($fm->{"black"}) eq "ARRAY") ? $fm->{"black"} : [0,0,0];
 # fm_additive and the target chain both read a black; the helper carries one.
 for my $k (0..2) {
  return _lut_native_refuse("the model black and the forward-model black differ")
   if(($fmb->[$k]||0) != ($black->[$k]||0));
 }
 my $gm=_lut_native_matrix(rgb_to_xyz_matrix_for_gamut($model->{"target_gamut"}));
 return _lut_native_refuse("the target gamut has no usable RGB-to-XYZ matrix")
  if(!defined($gm));
 my @req;
 push @req,"PGLUT3D 1";
 push @req,"size ".int($size);
 push @req,"order ".$order;
 push @req,"neutral_axis_identity ".($model->{"neutral_axis_identity"} ? 1 : 0);
 push @req,"neutral_neighborhood ".($model->{"neutral_neighborhood_identity_enabled"} ? 1 : 0);
 push @req,"target_gamma ".$gamma;
 push @req,"target_gamut ".sanitize_target_gamut($model->{"target_gamut"});
 push @req,"white_y "._lut_native_num($model->{"white_y"} || 0);
 push @req,"chromatic_white_y "._lut_native_num($model->{"chromatic_white_y"} || 0);
 # target_xyz_for_node picks the node white by Perl truthiness; resolve it here
 # rather than making the helper reproduce the semantics of ||.
 push @req,"node_white_y "._lut_native_num($model->{"chromatic_white_y"} || $model->{"white_y"} || 0);
 push @req,"black "._lut_native_vec($black);
 push @req,"gamut_rgb2xyz ".$gm;
 if($model->{"gamut_drive_matrix"}) {
  my $drive=_lut_native_matrix($model->{"gamut_drive_matrix"});
  return _lut_native_refuse("the gamut drive matrix is not a finite 3x3")
   if(!defined($drive));
  push @req,"seed matrix";
  push @req,"gamut_drive_matrix ".$drive;
 } else {
  my $peak=_lut_native_matrix($model->{"peak_inverse"});
  return _lut_native_refuse("the peak-inverse matrix is not a finite 3x3")
   if(!defined($peak));
  return _lut_native_refuse("the solve seed has no peak_y or contrib tables")
   if(ref($model->{"peak_y"}) ne "HASH" || ref($model->{"contrib"}) ne "HASH");
  push @req,"seed solve";
  push @req,"peak_inverse ".$peak;
  push @req,"peak_y ".join(" ",map { _lut_native_num($model->{"peak_y"}{$_} || 1) } qw(red green blue));
  my %ramp_level=map { ($_ => 1) } ramp_levels();
  my @kinds=qw(red green blue);
  for my $ch (0..2) {
   my $h=$model->{"contrib"}{$kinds[$ch]};
   return _lut_native_refuse("$kinds[$ch] has no contribution table")
    if(ref($h) ne "HASH");
   my @lv=sort { $a <=> $b } map { $_+0 } keys %{$h};
   # channel_inverse_level looks contrib up by the exact ramp_levels() key, so
   # a stray key would resolve differently in the helper's numeric match.
   foreach my $l (@lv) {
    return _lut_native_refuse("$kinds[$ch] carries contribution level $l, which is not a ramp level")
     if(!$ramp_level{$l});
   }
   push @req,"contrib $ch ".scalar(@lv);
   foreach my $l (@lv) {
    my $v=$h->{$l};
    return _lut_native_refuse("$kinds[$ch] contribution level $l is not a triple")
     if(ref($v) ne "ARRAY");
    push @req,_lut_native_num($l)." "._lut_native_vec($v);
   }
  }
 }
 push @req,sprintf("chroma_luma_comp %d %s",
  ($model->{"wrgb_chroma_luma_comp"} ? 1 : 0),_lut_native_num($model->{"wrgb_chroma_luma_comp_strength"} || 0));
 push @req,sprintf("mid_sat_blend %d %s",
  ($model->{"wrgb_mid_sat_matrix_blend"} ? 1 : 0),_lut_native_num($model->{"wrgb_mid_sat_matrix_blend_strength"} || 0));
 if(ref($model->{"white_axis"}) eq "HASH") {
  my @lv=sort { $a <=> $b } map { $_+0 } keys %{$model->{"white_axis"}};
  push @req,"white_axis ".scalar(@lv);
  foreach my $l (@lv) {
   my $v=$model->{"white_axis"}{$l};
   return _lut_native_refuse("white-axis level $l is not a triple")
    if(ref($v) ne "ARRAY");
   push @req,_lut_native_num($l)." "._lut_native_vec($v);
  }
 }
 for my $ch (0..2) {
  my $arr=$ramp->[$ch];
  return _lut_native_refuse("channel $ch has an empty measured ramp")
   if(ref($arr) ne "ARRAY" || !@{$arr});
  push @req,"ramp $ch ".scalar(@{$arr});
  foreach my $s (@{$arr}) {
   return _lut_native_refuse("a channel $ch ramp sample is malformed")
    if(ref($s) ne "ARRAY" || ref($s->[1]) ne "ARRAY");
   push @req,_lut_native_num($s->[0])." "._lut_native_vec($s->[1]);
  }
 }
 # fm_nonadd_corr accumulates inverse-distance weights sequentially, so the
 # sample ORDER is part of the result. Ship it as-is, skipping exactly the
 # entries fm_nonadd_corr itself skips.
 my $pts=(ref($fm->{"nonadd_samples"}) eq "ARRAY") ? $fm->{"nonadd_samples"} : [];
 my @na;
 foreach my $p (@{$pts}) {
  next if(ref($p) ne "HASH");
  my $f=$p->{"f"}; my $d=$p->{"d"};
  next if(ref($f) ne "ARRAY" || ref($d) ne "ARRAY");
  push @na,_lut_native_vec($f)." "._lut_native_vec($d);
 }
 push @req,"nonadd ".scalar(@na);
 push @req,@na;
 push @req,"end";
 return _lut_native_refuse("a model value was NaN or infinite")
  if($_lut_native_bad);
 return join("\n",@req)."\n";
}

# Fixed 64-node sample the runtime self-check re-solves in Perl: the 8 cube
# corners, the neutral diagonal and its 1-step neighbourhood, then further
# nodes drawn from a constant-seed LCG so the set is the same on every run and
# is not aligned to the profile lattice. Those draws are over the whole 0..n-1
# range per axis, so they can and do land on faces, edges and corners as well
# as inside the cube.
#
# The diagonal is not decoration. When greys are solved it carries the
# smallest distance to an int() cut point anywhere in the cube: the exact
# centre node lands on 50.0 percent -- 2048.0 code units, a cut point exactly
# -- on at least one channel, with the other two within about 1e-12 of it
# (measured 6.8e-13 and 9.1e-13 on the t/lut_model_fixture.pl display at both
# 17^3 and 33^3; the exact figures are model-dependent). That makes it the
# first place a libm or build-flag divergence would show, and it is why
# pgen_lut_solve.c reports the quantise margin rather than refusing on it.
sub _lut_native_check_nodes {
 my ($size)=@_;
 my $hi=$size-1;
 my $mid=int($hi/2);
 my $q1=int($hi/4);
 my $q3=int(3*$hi/4);
 my @pts=([0,0,0],[$hi,0,0],[0,$hi,0],[0,0,$hi],[$hi,$hi,0],[$hi,0,$hi],[0,$hi,$hi],[$hi,$hi,$hi],
  [$mid,$mid,$mid],[$q1,$q1,$q1],[$q3,$q3,$q3],[1,1,1],[$hi-1,$hi-1,$hi-1],
  [$mid,$mid,$mid+1],[$mid+1,$mid,$mid],[$q3,$q3-1,$q3]);
 my $s=1;
 while(scalar(@pts) < 64) {
  my @n;
  for my $k (0..2) { $s=($s*75+74) % 65537; push @n,$s % $size; }
  push @pts,\@n;
 }
 foreach my $pt (@{\@pts}) { foreach my $v (@{$pt}) { $v=0 if($v < 0); $v=$hi if($v > $hi); } }
 return \@pts;
}

sub _lut_native_verify {
 my ($model,$size,$order,$u16)=@_;
 my $prepared=_prepare_lut_solver_state($model,$size);
 my $n2=$size*$size;
 foreach my $pt (@{_lut_native_check_nodes($size)}) {
  my ($r,$g,$b)=@{$pt};
  my $off=(($order eq "r_slowest") ? ($r*$n2+$g*$size+$b) : ($b*$n2+$g*$size+$r))*3;
  my @want=_lut_node_u16($model,$r,$g,$b,$size,$prepared);
  for my $k (0..2) {
   next if($u16->[$off+$k] == $want[$k]);
   log_line(sprintf("lut native: self-check mismatch at node %d,%d,%d helper %d,%d,%d perl %d,%d,%d",
    $r,$g,$b,$u16->[$off],$u16->[$off+1],$u16->[$off+2],$want[0],$want[1],$want[2]));
   return 0;
  }
 }
 return 1;
}

sub _lut_native_u16 {
 my ($model,$size,$order)=@_;
 if(!_lut_native_enabled()) {
  log_line("lut native: disabled by PGEN_AUTOCAL_LUT_NATIVE, Perl cube");
  return undef;
 }
 if(ref($model) ne "HASH" || ref($model->{"forward_model"}) ne "HASH") {
  log_line("lut native: model is not expressible in the helper protocol (no forward model), Perl cube");
  return undef;
 }
 # The helper implements only node_output_pct's forward-model branch. A
 # residual grid would be silently ignored, so refuse the model outright.
 if($model->{"residual_grid"}) {
  log_line("lut native: residual-grid model, Perl cube");
  return undef;
 }
 my $bin=_lut_native_helper();
 if(!-x $bin) {
  # An appliance deploy that rsyncs without permissions leaves the vendored
  # binary readable but not executable, which would otherwise cost 90 s per
  # cube in Perl on every run with nothing in the log to explain it.
  if(!-f $bin) {
   log_line("lut native: helper $bin is not installed, Perl cube");
   return undef;
  }
  chmod(0755,$bin);
  if(!-x $bin) {
   log_line("lut native: $bin exists but is not executable ($!), Perl cube");
   return undef;
  }
  log_line("lut native: restored the executable bit on $bin");
 }
 my $req;
 my $built=eval { $req=_lut_native_request($model,$size,$order); 1 };
 if(!$built) {
  my $err=$@||"unknown"; $err =~ s/\s+$//;
  log_line("lut native: request build died ($err), Perl cube");
  return undef;
 }
 if(!defined($req)) {
  my $why=($_lut_native_reason ne "") ? $_lut_native_reason : "unknown";
  log_line("lut native: model not expressible in the helper protocol ($why), Perl cube");
  return undef;
 }
 my $request_key=_lut_native_request_key($bin,$req);
 if($_lut_native_success_key eq $request_key
  && $_lut_native_success_size == $size
  && $_lut_native_success_packed ne "") {
  log_line("lut native: reused the verified packed solve for equivalent $order output");
  return _lut_native_codes_from_canonical(
   $_lut_native_success_packed,$size,$order);
 }
 if(exists($_lut_native_failures{$request_key})) {
  my $failure=$_lut_native_failures{$request_key};
  log_line("lut native: cached $failure->{class} failure for an equivalent request, Perl cube");
  return undef;
 }
 # A run generates the export cube and the LG payload back to back, so pid and
 # second are not enough to keep the two staging directories apart.
 my $tmpdir=sprintf("/tmp/lutnat_%d_%d_%d",$$,time(),++$_lut_native_seq);
 if(!mkdir($tmpdir,0700)) {
  log_line("lut native: mkdir $tmpdir failed ($!), Perl cube");
  return undef;
 }
 my $reqpath="$tmpdir/req.txt";
 my $staged=0;
 if(open(my $rq,'>',$reqpath)) {
  print $rq $req;
  $staged=1 if(close($rq));
 }
 if(!$staged) {
  log_line("lut native: could not stage the request ($!), Perl cube");
  unlink($reqpath); rmdir($tmpdir);
  return undef;
 }
 # The request outgrows a 64K pipe buffer on a dense lattice, so it is handed
 # in on fd 0 rather than written into the same child we are reading back.
 my $pid=open(my $rd,"-|");
 if(!defined($pid)) {
  log_line("lut native: fork failed ($!), Perl cube");
  unlink($reqpath); rmdir($tmpdir);
  return undef;
 }
 if($pid == 0) {
  open(STDIN,'<',$reqpath) or exit 127;
  # Explicit indirect-object form: exec LIST would hand a helper path
  # containing shell metacharacters to /bin/sh.
  exec {$bin} $bin;
  exit 127;
 }
 binmode($rd);
 my $blob;
 # The solve is bounded (18 LM iterations per node, a fixed node count), so a
 # helper that has not finished in this long is wedged, not merely slow.
 my $timed_out=0;
 eval {
  local $SIG{"ALRM"}=sub { $timed_out=1; die "timeout\n"; };
  alarm(_lut_native_timeout($size));
  local $/;
  $blob=<$rd>;
  alarm(0);
  1;
 } or do { alarm(0); };
 if($timed_out) {
  kill('KILL',$pid);
  close($rd);
  waitpid($pid,0);
  unlink($reqpath); rmdir($tmpdir);
  return _lut_native_remember_failure($request_key,"timeout",
   "lut native: helper did not finish within "._lut_native_timeout($size)."s, killed it, Perl cube");
 }
 close($rd);
 my $status=$?;
 unlink($reqpath);
 rmdir($tmpdir);
 if($status != 0) {
  my $why=defined($blob) ? (split(/\n/,$blob))[0] : "";
  $why="" if(!defined($why));
  # $status is the raw wait status: a child killed by a signal reports exit 0
  # in the high byte, which read as a clean run.
  my $how=($status & 127) ? sprintf("killed by signal %d",$status & 127)
   : sprintf("exit %d",$status >> 8);
  my $class=($why =~ /^PGLUT3D \d+ error /) ? "request_rejection" : "helper_process";
  return _lut_native_remember_failure($request_key,$class,
   sprintf("lut native: helper %s%s, Perl cube",$how,($why ne "") ? " ($why)" : ""));
 }
 my $want=3*$size*$size*$size;
 my $hdr="PGLUT3D 1 ok\n";
 if(!defined($blob) || index($blob,$hdr) != 0) {
  return _lut_native_remember_failure($request_key,"malformed_response",
   "lut native: bad response header, Perl cube");
 }
 my $nl=index($blob,"\n",length($hdr));
 my $count=($nl > 0) ? substr($blob,length($hdr),$nl-length($hdr)) : "";
 if($count !~ /\Acodes (\d+)\z/ || $1+0 != $want) {
  return _lut_native_remember_failure($request_key,"malformed_response",
   "lut native: response declared '$count', wanted $want codes, Perl cube");
 }
 my $tail=substr($blob,$nl+1);
 if(substr($tail,-4) ne "end\n") {
  return _lut_native_remember_failure($request_key,"malformed_response",
   "lut native: response was truncated, Perl cube");
 }
 substr($tail,-4)="";
 if($tail =~ /[^0-9 \n]/) {
  return _lut_native_remember_failure($request_key,"malformed_response",
   "lut native: response carried a non-numeric token, Perl cube");
 }
 my @u16=map { $_+0 } split(' ',$tail);
 if(scalar(@u16) != $want) {
  return _lut_native_remember_failure($request_key,"malformed_response",
   "lut native: response had ".scalar(@u16)." codes, wanted $want, Perl cube");
 }
 foreach my $v (@u16) {
  next if($v <= 4095);
  return _lut_native_remember_failure($request_key,"parity_range",
   "lut native: response carried an out-of-range code $v, Perl cube");
 }
 # Bounded, logged, self-healing: re-solve a fixed 64-node sample in Perl and
 # discard the whole helper cube on any disagreement. This will not catch a
 # single isolated flip, but it catches every systematic divergence -- wrong
 # libm, wrong build flags, a skewed deploy, a protocol field lost in a
 # refactor -- which is the failure mode that actually ships.
 if(!_lut_native_verify($model,$size,$order,\@u16)) {
  return _lut_native_remember_failure($request_key,"parity_range",
   "lut native: self-check failed, discarding the helper cube");
 }
 $_lut_native_success_key=$request_key;
 $_lut_native_success_size=$size;
 $_lut_native_success_packed=_lut_native_canonical_pack(\@u16,$size,$order);
 return \@u16;
}

sub generate_lut_cube {
 my ($model,$size)=@_;
 $size ||= 17;
 my $native=_lut_native_u16($model,$size,"r_slowest");
 if($native) {
  log_line("lut generate: cube ${size}^3 via native helper");
  my $prepared=_prepare_lut_solver_state($model,$size);
  my @nodes;
  for my $pt ([0,0,0],[$size-1,0,0],[0,$size-1,0],[0,0,$size-1],[$size-1,$size-1,$size-1]) {
   my ($r,$g,$b)=@{$pt};
   my $out=node_output_pct($model,$r,$g,$b,$size,$prepared);
   my @v=map { int(clamp($_,0,100)*4095/100+0.5) } @{$out};
   push @nodes,{ in=>[$r,$g,$b], out_pct=>$out, out_12bit=>\@v };
  }
  return ($native,\@nodes);
 }
 my $workers=_lut_gen_workers($size);
 return _generate_lut_cube_serial($model,$size) if($workers <= 1);
 my $prepared=_prepare_lut_solver_state($model,$size);
 my $tmpdir=sprintf("/tmp/lutcube_%d_%d", $$, time());
 if(!mkdir($tmpdir,0700)) {
  log_line("lut generate: mkdir $tmpdir failed ($!), serial cube");
  return _generate_lut_cube_serial($model,$size);
 }
 my $per=int(($size+$workers-1)/$workers);
 my @pids;
 for(my $w=0;$w<$workers;$w++) {
  my $r0=$w*$per; my $r1=$r0+$per; $r1=$size if($r1 > $size);
  next if($r0 >= $size);
  my $pid=fork();
  if(!defined $pid) { log_line("lut generate: fork failed on cube worker $w"); last; }
  if($pid == 0) {
   my @u16;
   for(my $r=$r0;$r<$r1;$r++) {
    for(my $g=0;$g<$size;$g++) {
     for(my $b=0;$b<$size;$b++) {
      push @u16,_lut_node_u16($model,$r,$g,$b,$size,$prepared);
     }
    }
   }
   if(open(my $fh,'>',"$tmpdir/w$w.raw")) { binmode($fh); print $fh pack('S*',@u16); close($fh); }
   exit 0;
  }
  push @pids,[$w,$pid];
 }
 my $ok=1;
 foreach my $job (@pids) {
  my $cpid=waitpid($job->[1],0);
  $ok=0 if($cpid < 0 || ($? >> 8) != 0);
 }
 my @u16;
 if($ok) {
  for(my $w=0;$w<$workers;$w++) {
   my $path="$tmpdir/w$w.raw";
   next unless(-f $path);
   if(open(my $fh,'<',$path)) {
    binmode($fh); local $/; my $blob=<$fh>; close($fh);
    push @u16, unpack('S*',$blob) if(defined $blob && length($blob));
   }
   unlink($path);
  }
 }
 rmdir($tmpdir);
 if(!$ok || scalar(@u16) != 3*$size*$size*$size) {
  log_line("lut generate: parallel cube failed (ok=$ok n=".scalar(@u16)."), serial fallback");
  return _generate_lut_cube_serial($model,$size);
 }
 log_line("lut generate: cube ${size}^3 via $workers workers");
 # Preview corners only — payload/export do not depend on these nodes.
 my @nodes;
 for my $pt ([0,0,0],[$size-1,0,0],[0,$size-1,0],[0,0,$size-1],[$size-1,$size-1,$size-1]) {
  my ($r,$g,$b)=@{$pt};
  my $out=node_output_pct($model,$r,$g,$b,$size,$prepared);
  my @v=map { int(clamp($_,0,100)*4095/100+0.5) } @{$out};
  push @nodes,{ in=>[$r,$g,$b], out_pct=>$out, out_12bit=>\@v };
 }
 return (\@u16,\@nodes);
}

sub generate_lut_lg_payload {
 my ($model,$size)=@_;
 $size ||= 33;
 my $native=_lut_native_u16($model,$size,"r_fastest");
 if($native) {
  log_line("lut generate: payload ${size}^3 via native helper");
  return $native;
 }
 my $workers=_lut_gen_workers($size);
 return _generate_lut_lg_payload_serial($model,$size) if($workers <= 1);
 my $prepared=_prepare_lut_solver_state($model,$size);
 my $tmpdir=sprintf("/tmp/lutpay_%d_%d", $$, time());
 if(!mkdir($tmpdir,0700)) {
  log_line("lut generate: mkdir $tmpdir failed ($!), serial payload");
  return _generate_lut_lg_payload_serial($model,$size);
 }
 my $per=int(($size+$workers-1)/$workers);
 my @pids;
 for(my $w=0;$w<$workers;$w++) {
  my $b0=$w*$per; my $b1=$b0+$per; $b1=$size if($b1 > $size);
  next if($b0 >= $size);
  my $pid=fork();
  if(!defined $pid) { log_line("lut generate: fork failed on payload worker $w"); last; }
  if($pid == 0) {
   my @u16;
   for(my $b=$b0;$b<$b1;$b++) {
    for(my $g=0;$g<$size;$g++) {
     for(my $r=0;$r<$size;$r++) {
      push @u16,_lut_node_u16($model,$r,$g,$b,$size,$prepared);
     }
    }
   }
   if(open(my $fh,'>',"$tmpdir/w$w.raw")) { binmode($fh); print $fh pack('S*',@u16); close($fh); }
   exit 0;
  }
  push @pids,[$w,$pid];
 }
 my $ok=1;
 foreach my $job (@pids) {
  my $cpid=waitpid($job->[1],0);
  $ok=0 if($cpid < 0 || ($? >> 8) != 0);
 }
 my @u16;
 if($ok) {
  for(my $w=0;$w<$workers;$w++) {
   my $path="$tmpdir/w$w.raw";
   next unless(-f $path);
   if(open(my $fh,'<',$path)) {
    binmode($fh); local $/; my $blob=<$fh>; close($fh);
    push @u16, unpack('S*',$blob) if(defined $blob && length($blob));
   }
   unlink($path);
  }
 }
 rmdir($tmpdir);
 if(!$ok || scalar(@u16) != 3*$size*$size*$size) {
  log_line("lut generate: parallel payload failed (ok=$ok n=".scalar(@u16)."), serial fallback");
  return _generate_lut_lg_payload_serial($model,$size);
 }
 log_line("lut generate: payload ${size}^3 via $workers workers");
 return \@u16;
}

# ---- Lattice-cube solve (generic measure -> solve -> export path) ----
# Baseline: white-preserving gamut matrix from W/R/G/B/K + neutral identity.
# Residual v2 (target-relative): under unity LUT, each measured node s yields
# XYZ_m = panel(s). We want panel(drive) = XYZ_target(s). Convert
# (XYZ_t - XYZ_m) through peak_inverse and local EOTF slope into a signal-
# domain drive delta, stored on the lattice and applied on top of the matrix
# baseline at generate time (drive-space trilinear). This replaces the old
# residual that compared meas to a peak-only additive prediction -- a
# different model from the matrix baseline, so volume profiles collapsed to
# matrix-like results.

sub _trl_slope {
 # Numerical d(relative luminance)/d(signal) of the target curve at a signal
 # fraction; floored so near-black residuals cannot explode into huge
 # signal-domain moves (they are noise-dominated anyway).
 my ($f,$gamma,$white_y,$black_y,$target_context)=@_;
 my $h=0.01;
 my $lo=$f-$h; $lo=0 if($lo < 0);
 my $hi=$f+$h; $hi=1 if($hi > 1);
 my $span=$hi-$lo;
 return 0.05 if($span <= 0);
 $target_context=autocal3d_target_context_for($gamma)
  if(ref($target_context) ne "HASH");
 my $slope=(target_relative_luminance_for_context(
             $target_context,$hi,$white_y,$black_y)
           -target_relative_luminance_for_context(
             $target_context,$lo,$white_y,$black_y))/$span;
 return ($slope > 0.05) ? $slope : 0.05;
}

# Continuous-percent form of the matrix baseline drive (same domain as
# gamut_matrix_output / neutral identity). Residuals are absolute drive
# deltas applied ON TOP of this baseline at generate time, so they must be
# computed relative to this baseline (not to the unity-LUT input signal).
sub baseline_drive_pct {
 my ($model,$fr,$fg,$fb)=@_;
 $fr=clamp($fr,0,1); $fg=clamp($fg,0,1); $fb=clamp($fb,0,1);
 if(!$model->{"white_retarget"} && abs($fr-$fg) < 1e-6 && abs($fg-$fb) < 1e-6) {
  return [ $fr*100, $fg*100, $fb*100 ];
 }
 my $M=$model->{"gamut_drive_matrix"};
 if(ref($M) eq "ARRAY") {
  my $gamma=$model->{"target_gamma"};
  my $gexp=($gamma eq "2.4" || lc($gamma||"") eq "bt1886") ? 2.4 : 2.2;
  # Match gamut_matrix_output linearisation (power / srgb / pq via target_gamma_linear).
  my $lin=[
   target_gamma_linear($fr,$gamma,$model->{"target_context"}),
   target_gamma_linear($fg,$gamma,$model->{"target_context"}),
   target_gamma_linear($fb,$gamma,$model->{"target_context"}),
  ];
  my $out=matrix3_vector_multiply($M,$lin);
  return [ map { (clamp($_,0,1) ** (1.0/$gexp)) * 100 } @{$out} ];
 }
 return [ $fr*100, $fg*100, $fb*100 ];
}

# Saturation weight for residual / near-grey protection.
# sat = (max-min)/max of input channels. Near greys stay matrix/identity so
# residual trilinear leakage cannot destroy greyscale or push +x CIE.
sub residual_sat_weight {
 my ($sat)=@_;
 $sat=0 if(!defined($sat) || $sat < 0);
 return 0 if($sat <= 0.05);
 return 1 if($sat >= 0.22);
 return ($sat-0.05)/(0.22-0.05);
}
sub residual_node_sat {
 my ($fr,$fg,$fb)=@_;
 my $mx=$fr; $mx=$fg if($fg > $mx); $mx=$fb if($fb > $mx);
 my $mn=$fr; $mn=$fg if($fg < $mn); $mn=$fb if($fb < $mn);
 return ($mx > 1e-9) ? (($mx-$mn)/$mx) : 0;
}

sub build_residual_grid {
 my ($model,$nodes,$config)=@_;
 return (undef,{reason=>"no interior nodes"}) if(ref($nodes) ne "ARRAY" || !@{$nodes});
 # Method-aware defaults. Caps are drive-fraction deltas ON TOP of the matrix
 # baseline (baseline-relative v3). Sparse hybrid/skeleton used to use 0.30
 # with unity-relative residuals that then stacked on M(s) and overshot; with
 # baseline-relative math a milder cap is correct.
 my $method_l=lc((ref($config) eq "HASH" ? ($config->{"method"}||$model->{"method"}||"") : "")||"");
 my $sparse_volume=($method_l eq "hybrid" || $method_l eq "skeleton") ? 1 : 0;
 my $has_fm=(ref($model->{"forward_model"}) eq "HASH") ? 1 : 0;
 my $default_cap=$has_fm ? 0.15 : ($sparse_volume ? 0.18 : 0.12);
 my $cap=(ref($config) eq "HASH" && ($config->{"solve_residual_cap"}||0) > 0)
  ? $config->{"solve_residual_cap"}+0 : $default_cap;
 my $gamma=$model->{"target_gamma"};
 my $white_y=$model->{"white_y"}||100;
 my $black_y=$model->{"black_y"}||0;
 my $black=$model->{"black"}||[0,0,0];
 my $peak_inverse=$model->{"peak_inverse"};
 return (undef,{reason=>"no peak inverse"}) if(ref($peak_inverse) ne "ARRAY");
 my %fs;
 foreach my $n (@{$nodes}) { $fs{sprintf("%.4f",$n->{"fr"})}=1; $fs{sprintf("%.4f",$n->{"fg"})}=1; $fs{sprintf("%.4f",$n->{"fb"})}=1; }
 my @fracs=sort { $a <=> $b } map { $_+0 } keys %fs;
 return (undef,{reason=>"lattice too small (".scalar(@fracs)." axis levels)"}) if(scalar(@fracs) < 3);
 my %fidx; for(my $i=0;$i<@fracs;$i++){ $fidx{sprintf("%.4f",$fracs[$i])}=$i; }
 my $noise_floor=(ref($config) eq "HASH" && defined($config->{"solve_residual_noise_floor"}) && ($config->{"solve_residual_noise_floor"}+0) >= 0)
  ? $config->{"solve_residual_noise_floor"}+0 : 0.0;
 # Neighbour smooth weight toward mean (0..1). Only average against OTHER
 # residual-bearing nodes -- never against zero-anchored corners/neutrals
 # (that was diluting every hybrid face centre toward matrix-like zero).
 # Sparse volume default 0.05; dense lattice 0.20.
 my $default_smooth=$sparse_volume ? 0.05 : 0.20;
 my $smooth=(ref($config) eq "HASH" && defined($config->{"solve_residual_smooth"}) && ($config->{"solve_residual_smooth"}+0) >= 0)
  ? ($config->{"solve_residual_smooth"}+0) : $default_smooth;
 $smooth=1 if($smooth > 1);
 # Soft dark floor: skip only near-black noise, but keep mid-dark primaries
 # that sat-sweep scores care about (was hard Y<0.5 nits -> lost low ramps).
 my $min_y=(ref($config) eq "HASH" && defined($config->{"solve_residual_min_y"}) && ($config->{"solve_residual_min_y"}+0) >= 0)
  ? $config->{"solve_residual_min_y"}+0 : 0.15;
 my %corr; my %raw;
 my ($used,$skipped,$capped,$shrunk,$fm_nodes)=(0,0,0,0,0);
 my ($rms_sum,$rms_n,$max_abs,$applied_sum,$applied_n)=(0,0,0,0,0);
 my ($err_y_sum,$err_y_n)=(0,0);
 foreach my $n (@{$nodes}) {
  my ($fr,$fg,$fb)=($n->{"fr"},$n->{"fg"},$n->{"fb"});
  my $key=join(":",$fidx{sprintf("%.4f",$fr)},$fidx{sprintf("%.4f",$fg)},$fidx{sprintf("%.4f",$fb)});
  # Exact neutrals stay zero -- 1D greyscale / DPG owns the grey ramp.
  my $is_neutral=(abs($fr-$fg) < 0.001 && abs($fg-$fb) < 0.001);
  if($is_neutral) { $corr{$key}=[0,0,0]; next; }
  # Limited-range pure primary: ~ (0.92, 0.06, 0.06). Count channels above
  # legal pedestal so monochromatic ramps are detected even with pedestal.
  my $mono_thr=0.08;
  my $n_hot=0;
  $n_hot++ if($fr > $mono_thr);
  $n_hot++ if($fg > $mono_thr);
  $n_hot++ if($fb > $mono_thr);
  my $is_mono=($n_hot <= 1); # black or pure R/G/B ramp (incl. legal pedestal)
  my $dom_ch=-1;
  if($is_mono && $n_hot == 1) {
   $dom_ch=0 if($fr >= $fg && $fr >= $fb);
   $dom_ch=1 if($fg > $fr && $fg >= $fb);
   $dom_ch=2 if($fb > $fr && $fb > $fg);
  }
  if($n_hot == 0) { $corr{$key}=[0,0,0]; next; } # black
  my $xyz_m=$n->{"xyz"};
  if(ref($xyz_m) ne "ARRAY" || ($xyz_m->[1]||0) < $min_y) { $skipped++; next; }
  my $sat=residual_node_sat($fr,$fg,$fb);
  my $sat_w=residual_sat_weight($sat);
  # Near-greys: force zero residual so pure greyscale and low-sat neutrals
  # stay on the white-preserving matrix / identity (greyscale ownership).
  if($sat_w <= 0) { $corr{$key}=[0,0,0]; next; }
  # Target appearance for this continuous signal (same rules as post-check).
  my $cw=$model->{"chromatic_white_y"} || $white_y;
  my $xyz_t;
  if(abs($fr-$fg) < 0.001 && abs($fg-$fb) < 0.001 && ref($model->{"white_axis"}) eq "HASH") {
   $xyz_t=interpolate_vec_by_level($model->{"white_axis"},$fr*100);
  } else {
   $xyz_t=target_rgb_to_xyz($fr,$fg,$fb,$gamma,$cw,$black,
    $model->{"target_gamut"},$model->{"target_context"});
  }
  if(ref($xyz_t) ne "ARRAY") { $skipped++; next; }
  my $delta=vec_sub($xyz_t,$xyz_m);
  $err_y_sum += ($delta->[1]||0)*($delta->[1]||0); $err_y_n++;
  my $seed=baseline_drive_pct($model,$fr,$fg,$fb);
  my @f=($fr,$fg,$fb);
  my @ideal_pct;
  # Preferred: invert the measured multi-level forward model to the target,
  # seeded at the matrix baseline. Residual = ideal - baseline (baseline-
  # consistent). Fallback: unity-signal peak_inverse residual, then rebased
  # onto the matrix baseline so generate (M(s)+res) matches the intent.
  if($has_fm) {
   my $ideal=fm_invert($model->{"forward_model"},$model,$xyz_t,$seed);
   @ideal_pct=map { clamp($ideal->[$_],0,100) } (0..2);
   $fm_nodes++;
  } else {
   my $dlin=matrix3_vector_multiply($peak_inverse,$delta);
   my $node_y=($xyz_m->[1]||0); $node_y=1 if($node_y < 1);
   my $floor=($noise_floor > 0) ? $noise_floor*sqrt($white_y/$node_y) : 0;
   for(my $ch=0;$ch<3;$ch++) {
    my $dsig=0;
    if(!$is_mono || $ch == $dom_ch) {
     my $sf=($is_mono && $dom_ch >= 0) ? $f[$dom_ch] : $f[$ch];
     my $slope=_trl_slope(
      $sf,$gamma,$white_y,$black_y,$model->{"target_context"});
     $dsig=$dlin->[$ch]/$slope;
     if($is_mono && $dom_ch == $ch) {
      my $peak_y=0;
      if(ref($model->{"peak_y"}) eq "HASH") {
       my $pk=$model->{"peak_y"}{($ch==0?"red":($ch==1?"green":"blue"))};
       $peak_y=$pk+0 if(defined($pk) && $pk+0 > 0);
      }
      if($peak_y > 0) {
       my $dY=($xyz_t->[1]||0)-($xyz_m->[1]||0);
       $dsig=($dY/$peak_y)/$slope;
      }
     }
    }
    if($floor > 0) {
     my $a=abs($dsig);
     if($a <= $floor) { $dsig=0; $shrunk++; }
     else { $dsig=($dsig > 0) ? ($dsig-$floor) : ($dsig+$floor); }
    }
    # Unity-domain ideal drive, then rebased to matrix baseline below.
    $ideal_pct[$ch]=clamp($f[$ch]*100 + $dsig*100,0,100);
   }
  }
  # Mono: residual only on the dominant channel (no off-axis desat floods).
  if($is_mono && $dom_ch >= 0) {
   for(my $ch=0;$ch<3;$ch++) {
    $ideal_pct[$ch]=$seed->[$ch] if($ch != $dom_ch);
   }
  }
  my @c;
  for(my $ch=0;$ch<3;$ch++) {
   my $dsig=(($ideal_pct[$ch]-$seed->[$ch])/100.0) * $sat_w;
   my $a=abs($dsig);
   $rms_sum+=$dsig*$dsig; $rms_n++;
   $max_abs=$a if($a > $max_abs);
   if(abs($dsig) > $cap) { $dsig=($dsig > 0) ? $cap : -$cap; $capped++; }
   $applied_sum+=$dsig*$dsig; $applied_n++;
   push @c,$dsig;
  }
  $corr{$key}=\@c;
  $raw{$key}=1;
  $used++;
 }
 return (undef,{reason=>"no usable interior nodes"}) if(!$used);
 # Light smoothing ONLY against residual-bearing neighbours. Averaging with
 # zero-anchored peak corners / neutrals (which always exist in %corr) used
 # to pull every hybrid edge residual toward zero -- making hybrid score
 # like matrix despite measuring 63 patches.
 my %smoothed;
 foreach my $key (keys %corr) {
  next if(!$raw{$key});
  my ($i,$j,$k)=split(/:/,$key);
  my @sum=(0,0,0); my $cnt=0;
  foreach my $d ([1,0,0],[-1,0,0],[0,1,0],[0,-1,0],[0,0,1],[0,0,-1]) {
   my $nk=($i+$d->[0]).":".($j+$d->[1]).":".($k+$d->[2]);
   next if(!$raw{$nk});
   next if(ref($corr{$nk}) ne "ARRAY");
   for(my $ch=0;$ch<3;$ch++){ $sum[$ch]+=$corr{$nk}[$ch]; }
   $cnt++;
  }
  if($cnt && $smooth > 0) {
   my $c=$corr{$key};
   my $keep=1-$smooth;
   $smoothed{$key}=[ map { $keep*$c->[$_]+$smooth*($sum[$_]/$cnt) } (0..2) ];
  }
 }
 foreach my $key (keys %smoothed) { $corr{$key}=$smoothed{$key}; }
 # Recompute applied RMS AFTER smooth so the report matches what generates.
 my ($post_sum,$post_n,$post_max)=(0,0,0);
 foreach my $key (keys %raw) {
  my $c=$corr{$key}; next if(ref($c) ne "ARRAY");
  for(my $ch=0;$ch<3;$ch++){
   my $v=$c->[$ch]||0;
   $post_sum+=$v*$v; $post_n++;
   my $a=abs($v); $post_max=$a if($a > $post_max);
  }
 }
 my $report={
  residual_definition => $has_fm ? "measured_inverse_baseline_v3" : "target_relative_baseline_v3",
  nodes_used => $used,
  nodes_skipped_dark => $skipped,
  channels_capped => $capped,
  channels_shrunk_to_zero => $shrunk,
  residual_cap => $cap,
  residual_noise_floor => $noise_floor,
  residual_smooth => $smooth,
  residual_min_y => $min_y,
  residual_signal_rms => $rms_n ? sqrt($rms_sum/$rms_n) : 0,
  residual_signal_max => $max_abs,
  residual_applied_rms => $post_n ? sqrt($post_sum/$post_n) : ($applied_n ? sqrt($applied_sum/$applied_n) : 0),
  residual_applied_max => $post_max,
  residual_target_err_y_rms => $err_y_n ? sqrt($err_y_sum/$err_y_n) : 0,
  residual_fm_nodes => $fm_nodes,
  residual_baseline => "matrix",
  residual_sat_taper => 1,
  axis_levels => scalar(@fracs),
  residual_profile => $sparse_volume ? "sparse_volume" : "dense",
 };
 return ({ fracs=>\@fracs, corr=>\%corr },$report);
}

sub apply_residual_correction {
 my ($model,$out,$r,$g,$b,$size)=@_;
 my $grid=$model->{"residual_grid"};
 return $out if(ref($grid) ne "HASH");
 my $fracs=$grid->{"fracs"};
 my $corr=$grid->{"corr"};
 my $n=scalar(@{$fracs});
 return $out if($n < 2 || $size < 2);
 # Residuals are baseline-relative drive deltas (ideal - matrix_baseline) and
 # are looked up at LUT INPUT coords so secondaries hit the measured nodes
 # after the gamut matrix remaps drives. A second saturation taper at apply
 # time kills trilinear leakage of pure-primary residuals onto near-greys
 # (which was destroying greyscale / pushing CIE +x between measured nodes).
 my $den=$size-1; $den=1 if($den < 1);
 my @f=(
  clamp(($r+0)/$den,0,1),
  clamp(($g+0)/$den,0,1),
  clamp(($b+0)/$den,0,1),
 );
 my (@lo,@t);
 for(my $ch=0;$ch<3;$ch++) {
  my $f=$f[$ch];
  my $c=0;
  $c++ while($c < $n-2 && $fracs->[$c+1] <= $f);
  my $span=$fracs->[$c+1]-$fracs->[$c];
  my $t=($span > 0) ? (($f-$fracs->[$c])/$span) : 0;
  $t=0 if($t < 0); $t=1 if($t > 1);
  push @lo,$c; push @t,$t;
 }
 my @add=(0,0,0);
 foreach my $di (0,1) { foreach my $dj (0,1) { foreach my $dk (0,1) {
  my $w=($di ? $t[0] : 1-$t[0])*($dj ? $t[1] : 1-$t[1])*($dk ? $t[2] : 1-$t[2]);
  next if($w <= 0);
  my $c=$corr->{($lo[0]+$di).":".($lo[1]+$dj).":".($lo[2]+$dk)};
  next if(ref($c) ne "ARRAY");
  for(my $ch=0;$ch<3;$ch++){ $add[$ch]+=$w*$c->[$ch]; }
 }}}
 # Inline sat taper (no helper calls) so regression tests that extract this
 # sub alone still parse, and near-greys cannot inherit primary residuals.
 my $mx=$f[0]; $mx=$f[1] if($f[1] > $mx); $mx=$f[2] if($f[2] > $mx);
 my $mn=$f[0]; $mn=$f[1] if($f[1] < $mn); $mn=$f[2] if($f[2] < $mn);
 my $sat=($mx > 1e-9) ? (($mx-$mn)/$mx) : 0;
 my $sat_w=($sat <= 0.05) ? 0 : (($sat >= 0.22) ? 1 : (($sat-0.05)/(0.22-0.05)));
 return $out if($sat_w <= 0);
 return [ map { $out->[$_]+100*$add[$_]*$sat_w } (0..2) ];
}

sub run_solve_only {
 my ($config)=@_;
 # Keep the profiling-series type through the standalone solve.  "cube" is
 # the export container, not the method that produced it; using it here made
 # every solved filename indistinguishable regardless of whether the source
 # series was matrix, hybrid, lattice, or skeleton.
 my $series_method=lc($config->{"method"}||"matrix");
 my $state={ status=>"running", solve_only=>json_true(), method=>$series_method,
  current_name=>"Solving 3D LUT from lattice readings", message=>"Building model",
  started_at=>int(time()*1000) };
 write_state($state);
 my $lattice=$config->{"lattice_readings"};
 $lattice=[] if(ref($lattice) ne "ARRAY");
 my %corner_kind=( "1,1,1"=>"white", "1,0,0"=>"red", "0,1,0"=>"green", "0,0,1"=>"blue", "0,0,0"=>"black" );
 my %corners; my @nodes; my @unusable;
 foreach my $rd (@{$lattice}) {
  next if(ref($rd) ne "HASH");
  my $name=$rd->{"name"}||"";
  next unless($name =~ m{^([0-9.]+)/([0-9.]+)/([0-9.]+)$});
  my ($fr,$fg,$fb)=($1/100,$2/100,$3/100);
  my $xyz=reading_xyz($rd);
  if(!$xyz) {
   # A named node whose reading is missing or not representable (for
   # example a no_reading timeout placeholder) must refuse the solve, not
   # silently thin the lattice or fabricate an exact-zero black.
   push @unusable,$name;
   next;
  }
  my $ck=join(",",map { $_ >= 0.999 ? 1 : ($_ <= 0.001 ? 0 : "x") } ($fr,$fg,$fb));
  $corners{$corner_kind{$ck}}=$xyz if(exists $corner_kind{$ck});
  push @nodes,{ fr=>$fr, fg=>$fg, fb=>$fb, xyz=>$xyz };
 }
 if(@unusable) {
  my $shown=join(", ",@unusable[0..($#unusable > 4 ? 4 : $#unusable)]);
  $shown.=" and ".(scalar(@unusable)-5)." more" if(scalar(@unusable) > 5);
  $state->{"status"}="error";
  $state->{"message"}=scalar(@unusable)." lattice readings are not usable ($shown) - re-measure the lattice";
  write_state($state);
  exit 1;
 }
 foreach my $need (qw(white red green blue)) {
  if(!$corners{$need}) {
   $state->{"status"}="error";
   $state->{"message"}="Lattice readings are missing the 100% $need corner - measure the full lattice first";
   write_state($state);
   exit 1;
  }
 }
 my @profile;
 foreach my $kind (qw(white red green blue)) {
  push @profile,{ step=>{kind=>$kind,level=>100,phase=>"profile"}, reading=>{X=>$corners{$kind}[0],Y=>$corners{$kind}[1],Z=>$corners{$kind}[2]}, read_time=>time() };
 }
 my $blackc=$corners{"black"}||[0,0,0];
 push @profile,{ step=>{kind=>"black",level=>0,phase=>"profile"}, reading=>{X=>$blackc->[0],Y=>$blackc->[1],Z=>$blackc->[2]}, read_time=>time() };
 my $model=model_from_readings("matrix",\@profile,$config);
 my $solve_report={ mode=>"matrix_only" };
 if(!$config->{"solve_matrix_only"}) {
  # Hybrid/skeleton: measured multi-level forward model STAYS on the generate
  # path (node_output_pct -> fm_invert). That is the whole point of the extra
  # reads -- matrix is only the Newton seed / near-grey blend, not the answer.
  # Lattice (no multi-level ramps) keeps baseline-relative residual on matrix.
  my $fm=(forward_model_method($config->{"method"}) && !$config->{"solve_disable_forward_model"})
   ? build_measured_forward_model($model,\@nodes,$config) : undef;
  if(ref($fm) eq "HASH") {
   $model->{"forward_model"}=$fm;
   $solve_report={ mode=>"measured_inverse", forward_ramp_levels=>$fm->{"ramp_levels"},
    forward_vol_levels=>$fm->{"vol_axis_levels"}, forward_nonadd_rms=>$fm->{"nonadd_rms"},
    forward_nonadd_count=>$fm->{"nonadd_count"}, nodes_used=>scalar(@nodes) };
  } else {
   my ($grid,$report)=build_residual_grid($model,\@nodes,$config);
   if($grid) {
    $model->{"residual_grid"}=$grid;
    $solve_report={ mode=>"matrix_plus_residuals", %{$report} };
   } else {
    $solve_report={ mode=>"matrix_only", residual_skip_reason=>(ref($report) eq "HASH" ? $report->{"reason"} : "unavailable") };
   }
  }
 }
 my $cube_size=int($config->{"solve_cube_size"}||33);
 $cube_size=33 unless($cube_size==17 || $cube_size==33 || $cube_size==65);
 $state->{"solve_cube_size"}=$cube_size;
 $state->{"cube_lut_size"}=$cube_size;
 $state->{"message"}="Building colour model from ".scalar(@nodes)." profile readings";
 $state->{"current_name"}="Building model";
 $state->{"solve_progress_pct"}=20;
 write_state($state);
 # Offline / standalone solve: host-app export only (.cube for Resolve, madVR,
 # etc.). No LG TV payload — that is AutoCal upload language and wastes time
 # generating a 33³ binary nobody downloads from this path.
 $state->{"message"}="Generating ${cube_size}³ export cube (".($cube_size**3)." nodes)";
 $state->{"current_name"}="Generating ${cube_size}³ cube";
 $state->{"solve_progress_pct"}=45;
 write_state($state);
 my ($cube_u16,$preview_nodes)=generate_lut_cube($model,$cube_size);
 $model->{"method"}=$series_method;
 $state->{"message"}="Writing ${cube_size}³ .cube export";
 $state->{"current_name"}="Writing .cube";
 $state->{"solve_progress_pct"}=90;
 write_state($state);
 # undef payload → export_lut writes .cube + .json only (no LG .bin).
 my $export=export_lut($cube_u16,undef,$model,$config,$cube_size);
 $state->{"status"}="complete";
 $state->{"message"}="3D LUT solved (${cube_size}³ export)";
 $state->{"current_name"}="3D LUT solved from ".scalar(@nodes)." profile readings";
 $state->{"solve_progress_pct"}=100;
 $state->{"export"}=$export;
 $state->{"solve_report"}=$solve_report;
 $state->{"cube_lut_size"}=$cube_size;
 $state->{"payload_lut_size"}=0;
 $state->{"lattice_nodes"}=scalar(@nodes);
 $state->{"signal_mode"}=$model->{"signal_mode"};
 $state->{"target_gamut"}=$model->{"target_gamut"};
 $state->{"target_gamma"}=$model->{"signal_gamma"}||$model->{"target_gamma"};
 $state->{"neutral_axis_identity"}=json_bool($model->{"neutral_axis_identity"});
 $state->{"neutral_axis_source"}=$model->{"neutral_axis_source"};
 $state->{"wrgb_mid_sat_matrix_blend"}=json_bool($model->{"wrgb_mid_sat_matrix_blend"});
 $state->{"wrgb_chroma_luma_comp"}=json_bool($model->{"wrgb_chroma_luma_comp"});
 $state->{"white_retarget"}=$model->{"white_retarget"} if($model->{"white_retarget"});
 write_state($state);
 log_line("solve_only complete: nodes=".scalar(@nodes)." cube=$cube_size mode=".($solve_report->{"mode"}||"")." greys=".($model->{"neutral_axis_identity"}?"identity":"included")." mid_sat_blend=".($model->{"wrgb_mid_sat_matrix_blend"}?1:0));
 return 1;
}

sub lg_calibration_end_unconfirmed_response {
 my ($response)=@_;
 return (ref($response) eq "HASH" && ($response->{"error_code"}//"") eq "lg-calibration-end-unconfirmed") ? 1 : 0;
}

sub preserve_unconfirmed_lg_calibration_session {
 my ($state,$response,$write_name)=@_;
 return 0 unless(ref($state) eq "HASH" && lg_calibration_end_unconfirmed_response($response));
 $write_name="LG calibration write" if(!defined($write_name) || $write_name eq "");
 $state->{"calibration_mode"}=JSON::PP::true;
 $state->{"calibration_mode_end_unconfirmed"}=JSON::PP::true;
 $state->{"calibration_end_retry_forbidden"}=JSON::PP::true;
 $state->{"calibration_error_code"}="lg-calibration-end-unconfirmed";
 $state->{"calibration_recovery_required"}=JSON::PP::true;
 $state->{"calibration_recovery_message"}="$write_name was accepted, but the TV did not confirm CAL_END. No fallback CAL_END will be sent from another connection. Restart the TV before another calibration.";
 write_state($state);
 return 1;
}

sub lg_calibration_end_retry_forbidden {
 my ($state)=@_;
 return (ref($state) eq "HASH" && $state->{"calibration_end_retry_forbidden"}) ? 1 : 0;
}

# ---- Imported-.cube upload path (method=imported) ----
# No profiling, no solve: parse an operator-supplied .cube (saved on the Pi
# by /api/3d-lut/import), trilinearly resample it to the LG platform payload
# and a 17-point export cube, then run the standard probe/upload flow.

sub parse_cube_file {
 my ($path)=@_;
 open(my $fh,'<',$path) or die "Unable to read imported .cube: $!\n";
 my $size=0; my @vals;
 while(my $line=<$fh>) {
  next if($line=~/^\s*(?:#|TITLE|DOMAIN_MIN|DOMAIN_MAX|LUT_1D)/);
  if($line=~/^\s*LUT_3D_SIZE\s+(\d+)/) { $size=$1+0; next; }
  push @vals,[$1+0,$2+0,$3+0] if($line=~/^\s*([-0-9.eE]+)\s+([-0-9.eE]+)\s+([-0-9.eE]+)\s*$/);
 }
 close($fh);
 die "Imported .cube missing LUT_3D_SIZE\n" if($size < 2 || $size > 129);
 die "Imported .cube has ".scalar(@vals)." nodes, expected ".($size**3)."\n" if(scalar(@vals) != $size**3);
 # Standard .cube node order: R fastest, B slowest.
 return { size=>$size, values=>\@vals };
}

sub imported_cube_sample {
 my ($cube,$fr,$fg,$fb)=@_;
 my $n=$cube->{"size"};
 my $vals=$cube->{"values"};
 my $axis=sub {
  my ($f)=@_;
  my $x=clamp($f,0,1)*($n-1);
  my $i0=int($x);
  $i0=$n-2 if($i0 >= $n-1);
  return ($i0,$x-$i0);
 };
 my ($r0,$tr)=$axis->($fr);
 my ($g0,$tg)=$axis->($fg);
 my ($b0,$tb)=$axis->($fb);
 my @out=(0,0,0);
 foreach my $db (0,1) { foreach my $dg (0,1) { foreach my $dr (0,1) {
  my $w=($dr ? $tr : 1-$tr)*($dg ? $tg : 1-$tg)*($db ? $tb : 1-$tb);
  next if($w <= 0);
  my $v=$vals->[($r0+$dr)+($g0+$dg)*$n+($b0+$db)*$n*$n];
  for my $c (0..2) { $out[$c]+=$w*$v->[$c]; }
 }}}
 return \@out;
}

sub build_imported_lut {
 my ($config,$state,$cube_size,$payload_grid)=@_;
 my $path=$config->{"imported_cube_path"}||"";
 die "Imported .cube path missing\n" if($path eq "");
 die "Imported .cube not found: $path\n" if(!-f $path);
 $cube_size=int($cube_size||$config->{"solve_cube_size"}||17);
 $cube_size=17 unless($cube_size==17 || $cube_size==33 || $cube_size==65);
 $state->{"current_name"}="Loading imported 3D LUT";
 $state->{"message"}="Parsing ".$path;
 write_state($state);
 my $cube=parse_cube_file($path);
 my $target_context=autocal3d_target_context_for(
  $config->{"target_gamma"},$config->{"signal_mode"});
 my $model={
  method => "imported",
  signal_mode => $config->{"signal_mode"}||"sdr",
  target_gamut => $config->{"target_gamut"}||"bt709",
  target_gamma => $config->{"target_gamma"}||"",
  target_context => $target_context,
  signal_gamma => $config->{"target_gamma"}||"",
  neutral_axis_source => "imported",
  imported_cube_path => $path,
  imported_cube_size => $cube->{"size"},
 };
 if($config->{"retry_upload_only"} && ref($state) eq "HASH") {
  foreach my $key (qw(white_y chromatic_white_y wrgb_white_ratio wrgb_comp_source
   wrgb_mid_sat_matrix_blend_strength drift neutral_axis_source)) {
   $model->{$key}=$state->{$key} if(exists($state->{$key}));
  }
  foreach my $key (qw(wrgb_chroma_luma_comp wrgb_mid_sat_matrix_blend
   neutral_axis_identity neutral_neighborhood_identity_enabled)) {
   $model->{$key}=$state->{$key} ? json_true() : json_false() if(exists($state->{$key}));
  }
 }
 # Export cube: R-SLOWEST fill to match generate_lut_cube — cube_text
 # emits through a transposed walk and assumes that memory order.
 my @cube_u16;
 my $csize=$cube_size;
 for(my $r=0;$r<$csize;$r++) { for(my $g=0;$g<$csize;$g++) { for(my $b=0;$b<$csize;$b++) {
  my $v=imported_cube_sample($cube,$r/($csize-1),$g/($csize-1),$b/($csize-1));
  push @cube_u16,map { int(clamp($_,0,1)*4095+0.5) } @{$v};
 }}}
 # LG payload (17^3 or 33^3): R-FASTEST fill to match generate_lut_lg_payload.
 # A failed commit retry supplies the exact exported binary from the original
 # solve.  Reuse those bytes instead of reconstructing the payload from the
 # smaller downloadable cube; the exported .cube (17-point by default) cannot
 # reproduce every 33-point node exactly and a retry must be byte-for-byte
 # identical to the first attempt.
 my @payload_u16;
 my $psize=int($payload_grid||lg_payload_grid_for_config($config));
 die "LG 3D LUT platform geometry is unknown; refusing to build an upload payload\n"
  if($psize != 17 && $psize != 33);
 my $exact_payload_path=$config->{"imported_payload_path"}||"";
 if($exact_payload_path ne "") {
  die "Imported LG payload not found: $exact_payload_path\n" if(!-f $exact_payload_path);
  my $raw=read_file($exact_payload_path);
  my $expected_values=$psize**3*3;
  my $expected_bytes=$expected_values*2;
  die "Imported LG payload has ".length($raw)." bytes, expected $expected_bytes\n"
   if(length($raw) != $expected_bytes);
  @payload_u16=unpack("v*",$raw);
  die "Imported LG payload has ".scalar(@payload_u16)." values, expected $expected_values\n"
   if(scalar(@payload_u16) != $expected_values);
  foreach my $value (@payload_u16) {
   die "Imported LG payload contains a value outside the 12-bit range\n" if($value < 0 || $value > 4095);
  }
  $model->{"imported_payload_path"}=$exact_payload_path;
  $model->{"exact_payload_reused"}=json_true();
  $state->{"retry_payload_reused"}=json_true();
  log_line("imported cube: path=$path size=".$cube->{"size"}." resampled to cube=$csize; exact ${psize}-point payload reused from $exact_payload_path");
 } else {
  for(my $b=0;$b<$psize;$b++) { for(my $g=0;$g<$psize;$g++) { for(my $r=0;$r<$psize;$r++) {
   my $v=imported_cube_sample($cube,$r/($psize-1),$g/($psize-1),$b/($psize-1));
   push @payload_u16,map { int(clamp($_,0,1)*4095+0.5) } @{$v};
  }}}
  log_line("imported cube: path=$path size=".$cube->{"size"}." resampled to cube=$csize payload=$psize");
 }
 return ($model,\@cube_u16,\@payload_u16);
}

sub cube_text {
 my ($u16,$size,$title)=@_;
 my $text="TITLE \"".$title."\"\n";
 $text.="LUT_3D_SIZE $size\n";
 $text.="DOMAIN_MIN 0.0 0.0 0.0\nDOMAIN_MAX 1.0 1.0 1.0\n";
 # Standard .cube node order is RED fastest / BLUE slowest. generate_lut_cube
 # fills @$u16 red-slowest (r outer loop), so emit through a transposed index
 # walk — a straight dump hands external tools an R<->B swapped lattice
 # (neutral axis looks fine, chromatic corrections land on the wrong axes).
 for(my $b=0;$b<$size;$b++) {
  for(my $g=0;$g<$size;$g++) {
   for(my $r=0;$r<$size;$r++) {
    my $i=(($r*$size+$g)*$size+$b)*3;
    $text.=sprintf("%.9f %.9f %.9f\n",$u16->[$i]/4095,$u16->[$i+1]/4095,$u16->[$i+2]/4095);
   }
  }
 }
 return $text;
}

sub export_lut {
 my ($cube_u16,$payload_u16,$model,$config,$cube_size)=@_;
 $cube_size=17 if(!defined($cube_size) || $cube_size !~ /^\d+$/ || $cube_size < 2);
 my $dir=$config->{"lut_dir"}||"/var/lib/PGenerator/lg/luts";
 my $stamp=strftime("%Y%m%d_%H%M%S",localtime());
 my $method=sanitize_name($model->{"method"}||"ramp");
 my $picture=sanitize_name($config->{"picture_mode"}||"active");
 my $display_model_raw=$config->{"display_model"}||"";
 my $display_model=($display_model_raw ne "") ? sanitize_name($display_model_raw) : "";
 my ($signal_mode)=sanitize_signal_mode($model->{"signal_mode"}||$config->{"signal_mode"}||"sdr");
 my $gamut=sanitize_target_gamut($model->{"target_gamut"}||$config->{"target_gamut"},$signal_mode);
 my $gamma=sanitize_target_gamma($model->{"signal_gamma"}||$config->{"target_gamma"},$signal_mode);
 my $base="$dir/${stamp}_".($display_model ne "" ? "${display_model}_" : "").sanitize_name($signal_mode)."_${method}_${picture}_".sanitize_name($gamut)."_".sanitize_name($gamma);
 my $solve_only=!!(ref($config) eq "HASH" && $config->{"solve_only"});
 my $imported_lut=($method eq "imported") ? 1 : 0;
 # Offline export is display-agnostic host-app LUT; AutoCal upload keeps the LG title.
 my $title=$solve_only
  ? ("PGenerator ".signal_mode_label($signal_mode)." $method ".target_gamut_label($gamut)." ".target_gamma_label($gamma))
  : ("PGenerator LG".($display_model ne "" ? " $display_model" : "")." ".signal_mode_label($signal_mode)." $method $picture ".target_gamut_label($gamut)." ".target_gamma_label($gamma));
 my $have_payload=(ref($payload_u16) eq "ARRAY" && scalar(@{$payload_u16})>0) ? 1 : 0;
 my $binary="";
 my $payload_size=0;
 if($have_payload) {
  $binary=pack("v*",@{$payload_u16});
  $payload_size=lg_3d_grid_from_value_count(scalar(@{$payload_u16}));
  die "LG 3D LUT payload has an unsupported value count\n" if(!$payload_size);
  write_file("$base.bin",$binary,1) or die "Unable to write LG 3D LUT payload\n";
 }
 write_file("$base.cube",cube_text($cube_u16,$cube_size,$title),0) or die "Unable to write cube export\n";
 write_file("$base.json",$json->encode({
  status => "ok",
  method => $method,
  picture_mode => $picture,
  display_model => $display_model,
  signal_mode => $signal_mode,
  target_gamut => $gamut,
  target_gamma => $gamma,
  title => $title,
  solve_only => json_bool($solve_only),
  lut_size => $cube_size,
  cube_lut_size => $cube_size,
  payload_lut_size => $payload_size,
  payload_bits => ($have_payload ? 12 : 0),
  payload_endianness => ($have_payload ? "little-endian uint16" : undef),
  payload_axis_order => ($have_payload ? "R fastest, G middle, B slowest" : undef),
  payload_channel_order => ($have_payload ? "RGB values per node" : undef),
  cube_axis_order => "R fastest, G middle, B slowest (standard .cube)",
  # The white the colours were aimed at, for a later fine tune.
  target_white => ($imported_lut ? undef : [ map { sprintf("%.4f",$_)+0 } autocal3d_target_white_xy() ]),
  neutral_axis_source => $model->{"neutral_axis_source"},
  neutral_axis_protection => $model->{"neutral_neighborhood_identity_enabled"}
   ? "exact diagonal identity, neighbours balanced so greys stay put"
   : "exact diagonal identity",
  neutral_neighborhood_identity_enabled => json_bool($model->{"neutral_neighborhood_identity_enabled"}),
  lg_generation => (ref($config->{"lg_generation"}) eq "HASH") ? $config->{"lg_generation"} : undef,
  drift => $model->{"drift"},
 }),0);
 return {
  cube_path => "$base.cube",
  payload_path => ($have_payload ? "$base.bin" : undef),
  metadata_path => "$base.json",
  cube_values => scalar(@{$cube_u16}),
  payload_values => ($have_payload ? scalar(@{$payload_u16}) : 0),
  payload_bytes => length($binary),
 };
}

# Per-step read deadline for the 3D profile (W/R/G/B at IRE 100, Black at IRE 0).
# Mirrors the IRE-bucketed table in meter_lg_autocal.pl but with the 3D set
# in mind: peak (>=80 IRE) gets the standard 110s, low IRE/black gets the long
# tail so spotread averaging has time to return a clean reading.
sub read_timeout_for_step {
 my ($step,$override)=@_;
 if(defined($override) && $override =~ /^\d+$/ && $override >= 10) {
  return $override+20;
 }
 my $ire=(ref($step) eq "HASH" && defined($step->{"ire"})) ? ($step->{"ire"}+0) : 100;
 return 240 if($ire <= 5);
 return 210 if($ire <= 10);
 return 180 if($ire <= 25);
 return 150 if($ire <= 50);
 return 120;
}

# Shared profile target math. Fixture reads and Low Light Handler selection use
# this same path so there is no second transfer-function implementation.
sub profile_target_xyz_for_step {
 my ($step,$config,$white_y,$black_y)=@_;
 return undef if(ref($step) ne "HASH" || ref($config) ne "HASH");
 return undef if(!defined($white_y) || $white_y <= 0);
 $black_y=0 if(!defined($black_y) || $black_y < 0 || $black_y >= $white_y);
 my $range_y=$white_y-$black_y;
 my $target_gamut=$config->{"target_gamut"}||"bt709";
 my $target_gamma=$config->{"target_gamma"}||"bt1886";
 my $target_context=autocal3d_target_context_for(
  $target_gamma,$config->{"signal_mode"});
 my $black=rgb_to_xyz_for_gamut($target_gamut,1,1,1,$black_y);
 my $level=($step->{"level"}||0)/100;
 my $gamma=target_relative_luminance_for_context(
  $target_context,$level,$white_y,$black_y);
 my $kind=$step->{"kind"}||"black";
 if($kind eq "node") {
  my $chan=sub { target_relative_luminance_for_context(
   $target_context,clamp(($_[0]||0)/100,0,1),$white_y,$black_y) };
  return vec_add($black,rgb_to_xyz_for_gamut($target_gamut,
   $chan->($step->{"signal_r_pct"}),$chan->($step->{"signal_g_pct"}),$chan->($step->{"signal_b_pct"}),$range_y));
 }
 return $black if($kind eq "black");
 return vec_add($black,rgb_to_xyz_for_gamut($target_gamut,$gamma,$gamma,$gamma,$range_y)) if($kind eq "white");
 return vec_add($black,rgb_to_xyz_for_gamut($target_gamut,$gamma,0,0,$range_y)) if($kind eq "red");
 return vec_add($black,rgb_to_xyz_for_gamut($target_gamut,0,$gamma,0,$range_y)) if($kind eq "green");
 return vec_add($black,rgb_to_xyz_for_gamut($target_gamut,0,0,$gamma,$range_y));
}

sub autocal3d_expected_target_y_for_low_light {
 my ($config,$step)=@_;
 return undef if(ref($config) ne "HASH" || ref($step) ne "HASH");
 foreach my $key (qw(target_Y dv_absolute_target_y custom_target_nits)) {
  next if(!exists($step->{$key}));
  my $direct=bounded_number($step->{$key},-10_000_000,10_000_000);
  return (defined($direct) && $direct >= 0) ? $direct : undef;
 }
 my $black_y=0;
 foreach my $candidate (
  $config->{"low_light_expected_black_y"},
  (!$config->{"target_black_use_measured"} ? $config->{"target_black_luminance"} : undef),
  $config->{"fixture_black_y"}
 ) {
  my $number=bounded_number($candidate,-10_000_000,10_000_000);
  if(defined($number) && $number >= 0) { $black_y=$number; last; }
 }
 return $black_y if(($step->{"kind"}||"") eq "black");
 my $white_y;
 foreach my $candidate (
  $config->{"low_light_expected_white_y"},
  (!$config->{"target_white_use_measured"} ? $config->{"target_white_luminance"} : undef),
  $config->{"fixture_white_y"}
 ) {
  my $number=bounded_number($candidate,-10_000_000,10_000_000);
  if(defined($number) && $number > 0) { $white_y=$number; last; }
 }
 return undef if(!defined($white_y));
 my $target=profile_target_xyz_for_step($step,$config,$white_y,$black_y);
 my $target_y=(ref($target) eq "ARRAY")
  ? bounded_number($target->[1],-10_000_000,10_000_000) : undef;
 return (defined($target_y) && $target_y >= 0) ? $target_y : undef;
}

sub autocal3d_low_light_mode_for_step {
 my ($config,$step)=@_;
 return "off" if(ref($config) ne "HASH" || ref($config->{"low_light"}) ne "HASH" || !$config->{"low_light"}{"enabled"});
 my $mode=lc($config->{"low_light"}{"mode"}||"off");
 return "off" if($mode ne "a" && $mode ne "aa" && $mode ne "aaa");
 my $trigger=bounded_number($config->{"low_light"}{"trigger"},0,10_000_000);
 return "off" if(!defined($trigger) || $trigger <= 0);
 my $expected_y=autocal3d_expected_target_y_for_low_light($config,$step);
 return "off" if(!defined($expected_y) || $expected_y < 0);
 return ($expected_y < $trigger) ? $mode : "off";
}

sub autocal3d_requested_sample_count {
 my ($config,$active_mode)=@_;
 return 1 if(($active_mode||"off") eq "off");
 return 1 if(ref($config) ne "HASH");
 my $count=$config->{"low_light_requested_sample_count"};
 return 1 if(!defined($count) || $count!~/^(?:1|2|3|5)$/);
 return int($count);
}

sub read_request_id {
 my ($step)=@_;
 my $name=$step->{"phase"}."_".$step->{"kind"}."_".format_percent($step->{"level"});
 $name=~s/[^A-Za-z0-9_.-]+/_/g;
 return "autocal3d_".$$."_".int(time()*1000)."_".$name."_".int(rand(1000000));
}

# --- Pattern insertion (OLED stabilization) -------------------------
# Ported from usr/bin/meter_lg_autocal.pl: the 1D greyscale worker and
# meter_series.sh both honour the user's Meter Settings insertion knobs
# (grey flash + black reset between reads) to hold the OLED's ABL /
# pixel-charge state steady across long dim-patch sequences. The 3D
# worker's reads (profile patches, shadow-fix anchors, zone probe) ran
# WITHOUT insertion, letting the panel's near-black state drift across
# the loop. Same config keys, same behaviour; the "restore measurement
# patch" step is omitted because /api/meter/read displays the
# measurement patch itself and its delay_ms settle covers the
# black-to-patch transition.
our $_patch_insert_counter=0;
our $_patch_insert_last_time_ts=0;

sub _pi_sanitize_ms {
 my ($raw,$fallback,$max)=@_;
 $fallback//=0; $max//=120000;
 $raw=int($raw//0);
 $raw=$fallback if($raw < 0);
 $raw=$max if($raw > $max);
 return $raw;
}

sub _pi_sanitize_count {
 my ($raw,$fallback,$max)=@_;
 $fallback//=1; $max//=999;
 $raw=int($raw//1);
 $raw=$fallback if($raw < 1);
 $raw=$max if($raw > $max);
 return $raw;
}

sub _patch_insert_resolve {
 my ($config,$kind,$level)=@_;
 my $code_key="patch_insert_".$kind."_code";
 my $im_key="patch_insert_".$kind."_input_max";
 if(defined($config->{$code_key}) && $config->{$code_key} ne "") {
  my $im=int($config->{$im_key} // 255);
  $im=255 if($im <= 0);
  return (int($config->{$code_key}+0),$im);
 }
 my $mode=lc($config->{"signal_mode"}||"sdr");
 my %input=(signal_mode=>$mode,pattern_range=>"full",
  transport_range=>"full",max_bpc=>8);
 if($mode eq "hdr10") {
  $input{pq_luminance_percent}=1;
  $input{signal_peak_nits}=($config->{"max_luma"}||1000)+0;
 } elsif($mode eq "dv") {
  $input{pattern_range}="limited";
  $input{transport_range}="limited";
  $input{dv_series}=1;
  $input{dv_series_code_bits}=12;
  $input{dv_series_full_range}=0;
  $input{dv_interface}=$config->{"dv_interface"}||"standard";
 }
 my $policy=signal_code_policy(\%input);
 die "Unable to resolve 3D insertion signal-code policy\n" if(!$policy);
 my $result=signal_percent_to_code($policy,$level);
 die "Unable to convert 3D insertion signal percent\n" if(!$result);
 return ($result->{code},$result->{input_max});
}

# Blank the panel after profiling finishes and before the (often multi-minute)
# cube generate. Without this the last measured patch — frequently pure blue
# on lattice/hybrid orderings — sits on-screen for the whole solve and risks
# burn-in on WOLED. Prefer the idle "stop" pattern; fall back to an explicit
# full-field black patch if stop fails (e.g. mid-session guard quirks).
sub blank_display_for_solve {
 my ($config,$state)=@_;
 return if(ref($config) ne "HASH");
 return if($config->{"fixture_mode"});
 my $stop_result=api_json("POST","/api/pattern",{ name=>"stop" },10);
 my $mode="stop";
 my $ok=(ref($stop_result) eq "HASH" && ($stop_result->{"status"}||"") ne "error") ? 1 : 0;
 if(!$ok) {
  my $pattern_range=$config->{"pattern_signal_range"}||$config->{"signal_range"}||"";
  my $transport_range=$config->{"transport_signal_range"}||$config->{"signal_range"}||"";
  my $payload={
   name => "patch",
   r => 0, g => 0, b => 0,
   size => 100,
   input_max => 255,
   signal_mode => $config->{"signal_mode"}||"sdr",
   max_luma => $config->{"max_luma"}||1000,
   # Meter session may still hold the post-read stop guard; allow black through.
   allow_after_stop => json_true(),
  };
  $payload->{"signal_range"}=$pattern_range if($pattern_range ne "");
  $payload->{"transport_signal_range"}=$transport_range if($transport_range ne "");
  my $black_result=api_json("POST","/api/pattern",$payload,10);
  $mode="black";
  $ok=(ref($black_result) eq "HASH" && ($black_result->{"status"}||"") ne "error") ? 1 : 0;
 }
 if(ref($state) eq "HASH") {
  $state->{"solve_pattern_blank"}={
   mode => $mode,
   ok => $ok ? json_true() : json_false(),
  };
  write_state($state);
 }
 log_line("3D LUT solve pattern blank: $mode ".($ok ? "ok" : "failed"));
 return $ok;
}

sub apply_pattern_insert_before_read {
 my ($config,$step)=@_;
 return undef if(ref($config) ne "HASH" || !$config->{"patch_insert"});
 my $pattern_range=$config->{"pattern_signal_range"}||$config->{"signal_range"}||"";
 my $transport_range=$config->{"transport_signal_range"}||$config->{"signal_range"}||"";
 my $patch_enabled=$config->{"patch_insert_patch_enabled"} ? 1 : 0;
 my $patch_every=_pi_sanitize_count($config->{"patch_insert_patch_every"},1,999);
 my $patch_duration_ms=_pi_sanitize_ms($config->{"patch_insert_patch_duration_ms"},1000,30000);
 my $patch_level=($config->{"patch_insert_patch_level"}//10)+0;
 my $time_enabled=$config->{"patch_insert_time_enabled"} ? 1 : 0;
 # Keep the 3D/shadow-fix worker on the same operator-selected schedule as
 # the 1D worker instead of silently shortening SDR's 45-second interval.
 my $time_frequency_default_ms=(lc($config->{"signal_mode"}||"sdr") eq "sdr") ? 45000 : 5000;
 my $time_frequency_ms=_pi_sanitize_ms($config->{"patch_insert_time_frequency_ms"},$time_frequency_default_ms,120000);
 my $time_duration_ms=_pi_sanitize_ms($config->{"patch_insert_time_duration_ms"},5000,30000);
 my $time_level=($config->{"patch_insert_time_level"}//25)+0;
 my @inserts;
 my $now=int(time()*1000);
 if($time_enabled && ($_patch_insert_last_time_ts == 0 || ($now - $_patch_insert_last_time_ts) >= $time_frequency_ms)) {
  push @inserts,{ level => $time_level, duration_ms => $time_duration_ms, reason => "time", kind => "time" };
  $_patch_insert_last_time_ts=$now;
 }
 if($patch_enabled) {
  $_patch_insert_counter++;
  if(($_patch_insert_counter % $patch_every) == 0) {
   push @inserts,{ level => $patch_level, duration_ms => $patch_duration_ms, reason => "patch", kind => "patch" };
  }
 }
 return undef unless(@inserts);
 my $base_payload={
  name => "patch",
  size => 100,
  input_max => 255,
  signal_mode => $config->{"signal_mode"}||"sdr",
  max_luma => $config->{"max_luma"}||1000,
  # The meter session arms /tmp/webui_pattern_stop_guard during reads;
  # without allow_after_stop the renderer silently replaces the
  # insertion patch with "stop" and the flash never displays.
  allow_after_stop => json_true(),
 };
 $base_payload->{"signal_range"}=$pattern_range if($pattern_range ne "");
 $base_payload->{"transport_signal_range"}=$transport_range if($transport_range ne "");
 for my $ins (@inserts) {
  my ($code,$input_max)=_patch_insert_resolve($config,$ins->{"kind"},$ins->{"level"});
  my $dur_s=$ins->{"duration_ms"}/1000.0;
  log_line(($config->{"signal_mode"}||"sdr")." pattern insertion: reason=$ins->{reason} level=$ins->{level}% code=$code input_max=$input_max duration=".sprintf("%.3f",$dur_s)."s");
  my $insert_payload={%{$base_payload},input_max=>$input_max,r=>(0+$code),g=>(0+$code),b=>(0+$code)};
  my $insert_result=api_json("POST","/api/pattern",$insert_payload,10);
  return $insert_result->{"message"}||"Unable to display pattern insertion patch" if(($insert_result->{"status"}||"") eq "error");
  select(undef,undef,undef,$dur_s);
  # Black reset between the flash and the measurement patch.
  my $black_payload={%{$base_payload},input_max=>$input_max,r=>0,g=>0,b=>0};
  my $black_result=api_json("POST","/api/pattern",$black_payload,10);
  return $black_result->{"message"}||"Unable to display black insertion patch" if(($black_result->{"status"}||"") eq "error");
  select(undef,undef,undef,0.5);
 }
 return undef;
}
# ---------------------------------------------------------------------

sub read_step_once {
 my @args=@_;
 return PGCalibrationLog::measurement('3D LUT',PGCalibrationLog::from_config($args[0]),$args[1],$args[2],
  sub {read_step_once_impl(@args)});
}

sub read_step_once_impl {
 my ($config,$step)=@_;
 my $delay_ms=int($config->{"delay_ms"}||1000);
 # Settle-delay floor, signal-mode aware -- mirrors the greyscale 1D autocal
 # worker (meter_lg_autocal.pl). HDR10 patches stabilise fast, so a 1800ms
 # floor just leaves the profile patches (W/R/G/B) on screen ~800ms longer per
 # read than the greyscale stage for no accuracy gain. SDR/other keeps 1800ms.
 my $delay_floor=lc($config->{"signal_mode"}||"sdr") =~ /^(?:hdr10|dv)$/ ? 1000 : 1800;
 $delay_ms=$delay_floor if($delay_ms < $delay_floor);
 my $request_id=read_request_id($step);
 my $payload={
  display_type => $config->{"display_type"}||"lcd",
  # Keep profile measurements on the observer selected when AutoCal began.
  # The meter API otherwise defaults each request to CIE 1931.
  observer => (($config->{"observer"}||"") =~ /^(?:1931_2|1964_10|2015_2|2015_10)$/ ? $config->{"observer"} : "1931_2"),
  # Forward the operator's CCSS override to the per-step payload so the
  # WebUI's meter session keeps the custom CCSS active through every patch.
  # The display_type token is now a tech key (post-split); the override
  # token is independently resolved on the server side via
  # resolve_ccss_override().
  ccss_override => $config->{"ccss_override"}||"",
  patch_r => int($step->{"r"}||0),
  patch_g => int($step->{"g"}||0),
  patch_b => int($step->{"b"}||0),
  ire => $step->{"ire"}+0,
  stimulus => $step->{"stimulus"}+0,
  name => $step->{"name"}||"3D LUT patch",
  signal_r_pct => $step->{"signal_r_pct"}+0,
  signal_g_pct => $step->{"signal_g_pct"}+0,
  signal_b_pct => $step->{"signal_b_pct"}+0,
  patch_size => int($config->{"patch_size"}||10),
  input_max => int($step->{"input_max"}||255),
  delay_ms => $delay_ms,
  signal_range => $config->{"pattern_signal_range"}||$config->{"signal_range"}||"1",
  transport_signal_range => $config->{"transport_signal_range"}||$config->{"signal_range"}||"1",
  signal_mode => $config->{"signal_mode"}||"sdr",
  target_gamma => $config->{"target_gamma"}||"bt1886",
  target_gamut => $config->{"target_gamut"}||"bt709",
  max_luma => $config->{"max_luma"}||1000,
  refresh_rate => $config->{"refresh_rate"}||"",
  measurement_meter_port => $config->{"measurement_meter_port"}||"",
  request_id => $request_id,
  require_device_ready => $config->{"require_device_ready"} ? json_true() : json_false(),
 };
 # Per-step read deadline mirrors the 1D autocal worker: dim/peak buckets are
 # wide so spotread averaging has time to settle without forcing the WebUI to
 # treat the read as stale (default 150s was too short for black-on-OLED).
 my $read_timeout=read_timeout_for_step($step,undef)-20;
 $read_timeout=10 if($read_timeout < 10);
 $read_timeout=300 if($read_timeout > 300);
 $payload->{"read_timeout"}=int($read_timeout);
 # Average repeated physical readings below the target-Y trigger without
 # changing or reopening the Argyll process.
 $payload->{"low_light_session"}={ mode => "off", enabled => json_false() };
 my $active_low_light=autocal3d_low_light_mode_for_step($config,$step);
 my $read_sample_count=autocal3d_requested_sample_count($config,$active_low_light);
 $payload->{"low_light"}={
  mode => $active_low_light,
  enabled => ($active_low_light ne "off") ? json_true() : json_false(),
  requested_sample_count => $read_sample_count,
 };
 my $started=time();
 my $start=api_json("POST","/api/meter/read",$payload,55);
 return (undef,$start->{"message"}||"Unable to start meter read") if(($start->{"status"}||"") eq "error");
 # The session extends its per-sample budget by 30s after one communication
 # retry and reuses the extended value for every later sample, so a
 # multi-sample set legitimately outlives a bare per-sample multiple. The
 # grace stops this worker retiring a session ~50s before an aaa set that
 # took one comm retry would have returned.
 my $deadline=time()+read_timeout_for_step($step,$payload->{"read_timeout"})*$read_sample_count+($read_sample_count > 1 ? 45 : 0);
 my $poll_transport_failures=0;
 while(time() < $deadline) {
  return (undef,"cancelled") if(cancelled());
  my $result=api_json("GET","/api/meter/read/result",undef,10);
  my $status=$result->{"status"}||"";
  my $poll_message=$result->{"message"}||"";
  # One status-poll transport failure does not cancel the already-submitted
  # physical read. Re-poll the same request once; a second consecutive failure
  # is returned so the caller can retire the ambiguous session.
  if($status eq "error" && $poll_message=~/^Web UI API (?:timed out|read failed|is unavailable)/i) {
   $poll_transport_failures++;
   log_line("Meter result poll transport error; keeping request_id=$request_id in flight: $poll_message");
   return (undef,$poll_message) if($poll_transport_failures > 1);
   sleep(0.25);
   next;
  }
  $poll_transport_failures=0;
  if($status eq "ok" && ref($result->{"readings"}) eq "ARRAY" && @{$result->{"readings"}}) {
   next if(($result->{"request_id"}||"") ne "" && ($result->{"request_id"}||"") ne $request_id);
   my $reading=$result->{"readings"}[0];
   next if(($reading->{"request_id"}||"") ne "" && ($reading->{"request_id"}||"") ne $request_id);
   next if(defined($reading->{"timestamp"}) && ($reading->{"timestamp"}+1) < $started);
   $reading->{"name"}=$step->{"name"};
   $reading->{"ire"}=$step->{"ire"};
   $reading->{"stimulus"}=$step->{"stimulus"};
   $reading->{"r_code"}=$step->{"r"};
   $reading->{"g_code"}=$step->{"g"};
   $reading->{"b_code"}=$step->{"b"};
   reset_meter_session_success();
   return ($reading,undef);
  }
  return (undef,$result->{"message"}||"Meter read failed") if($status eq "error");
  sleep(0.35);
 }
 return (undef,"Meter read timed out");
}

sub fixture_reading_for_step {
 my ($step,$config)=@_;
 return undef if(!$config->{"fixture_mode"});
 my $white_y=$config->{"fixture_white_y"} || 100;
 my $black_y=$config->{"fixture_black_y"} || 0;
 $white_y=100 if($white_y <= 0);
 $black_y=0 if($black_y < 0 || $black_y >= $white_y);
 my $xyz=profile_target_xyz_for_step($step,$config,$white_y,$black_y);
 return { X=>$xyz->[0], Y=>$xyz->[1], Z=>$xyz->[2], x=>0, y=>0, luminance=>$xyz->[1], timestamp=>time() };
}

# Consecutive-transient-failure counter for errors that do not prove a logical
# read is still in flight (mirrors the greyscale worker). Poll transport errors
# are handled inside read_step_once, while incomplete/ambiguous reads are
# retired immediately below. Other one-off errors keep the child to avoid an
# unnecessary USB reopen and its kernel interface-claim race.
my $_meter_session_consecutive_transient_failures=0;
my $_METER_SESSION_TEARDOWN_THRESHOLD=2;

sub reset_meter_session_success {
 $_meter_session_consecutive_transient_failures=0;
}

sub maybe_reset_meter_session_after_read_error {
 my ($error)=@_;
 $error="" if(!defined($error));
 $error=~s/[\r\n]+/ /g;
 # Individual GET poll transport failures are absorbed inside read_step_once.
 # A timeout that reaches here is an incomplete logical read (or an ambiguous
 # POST), so another patch must not reuse this child.
 if($error=~/meter session closed for clean retry|meter read timed out|Web UI API (?:timed out|read failed|is unavailable)/i) {
  log_line("Retiring meter session after an incomplete or ambiguous read: $error");
  my $stop=api_json("POST","/api/meter/session/stop",undef,25);
  # This branch fires when the API transport is already failing, so the stop
  # itself can fail; record it, because the ambiguous child then survives and
  # only the request_id checks in read_step_once stand between its late
  # result and the next patch.
  log_line("Meter session stop was not confirmed: ".((ref($stop) eq "HASH" && $stop->{"message"}) ? $stop->{"message"} : "no response"))
   if(ref($stop) ne "HASH" || ($stop->{"status"}||"") eq "error");
  $_meter_session_consecutive_transient_failures=0;
  return;
 }
 return unless($error =~ /timeout|session|spotread|unavailable/i);
 $_meter_session_consecutive_transient_failures++;
 if($_meter_session_consecutive_transient_failures < $_METER_SESSION_TEARDOWN_THRESHOLD) {
  log_line("Transient meter read error (attempt $_meter_session_consecutive_transient_failures/$_METER_SESSION_TEARDOWN_THRESHOLD), keeping session for retry: $error");
  return;
 }
 log_line("Resetting meter session after $_meter_session_consecutive_transient_failures consecutive transient read errors: $error");
 api_json("POST","/api/meter/session/stop",undef,25);
 $_meter_session_consecutive_transient_failures=0;
}

# --- Null-read guard -------------------------------------------------------
# A meter that has drifted off the patch, gone to sleep, or lost its USB
# interface can still answer a read "successfully" with an all-zero
# measurement: X=Y=Z=0. Chromaticity is derived from XYZ, so x and y then come
# back pinned at 1/3 (reported as 0.3333 / 0.333333). Nothing downstream
# rejects that, so the zero lands in the profile as if the lit patch really
# were black, and the 3D solve bends the whole neighbourhood around it --
# which is what shows up as posterisation in the emitted LUT.
#
# The greyscale worker (meter_lg_autocal.pl) has carried the same test for its
# shadow ladder for a long time (invalid_low_shadow_reading). The numeric
# signature below is deliberately identical to it, INCLUDING the 0.0002
# chromaticity tolerance: the meter API hands back rounded JSON, so a real null
# read arrives as 0.3333 and would slip through any tighter window.
#
# Deliberately a sibling implementation rather than shared code: the only
# module both workers pull in is PGAutoCalRun.pm, which is loaded through an
# eval'd require and is fail-safe diagnostics, so a guard the run depends on
# must not live there -- and the gating half genuinely differs. The greyscale
# worker keys off IRE (its ladder is 0<ire<=10); this worker measures colour
# patches whose ire/stimulus fields are 0 while the patch is plainly lit (the
# CC24 post-check steps are built ire=>0, stimulus=>0 with real signal_*_pct
# drives), so "is this patch legitimately black" has to be answered from the
# signal drives instead.
sub step_drives_light {
 my ($step)=@_;
 return 0 if(ref($step) ne "HASH");
 my $max=0;
 my $have_drives=0;
 foreach my $key (qw(signal_r_pct signal_g_pct signal_b_pct)) {
  next if(!defined($step->{$key}));
  $have_drives=1;
  my $v=$step->{$key}+0;
  $max=$v if($v > $max);
 }
 if(!$have_drives) {
  # Steps built without explicit drives fall back to their level fields.
  foreach my $key (qw(stimulus ire level)) {
   next if(!defined($step->{$key}));
   my $v=$step->{$key}+0;
   $max=$v if($v > $max);
  }
 }
 return ($max > 0.1) ? 1 : 0;
}

# A deep single-channel lattice node can legitimately produce no measurable
# light after the TV's active 1D calibration has shaped that channel. Keep the
# strict null guard for every normal patch, but allow these lowest nodes to be
# confirmed against a visible neutral reference before treating zero as real.
# Compact progress of the HDR shadow fix for the WebUI panel. It rides on the
# status summary every poll, so it holds counters and per-pass lifts only.
sub shadow_fix_progress {
 my ($state,%set)=@_;
 return if(ref($state) ne "HASH");
 $state->{"shadow_fix_progress"}={} if(ref($state->{"shadow_fix_progress"}) ne "HASH");
 my $progress=$state->{"shadow_fix_progress"};
 foreach my $key (keys %set) { $progress->{$key}=$set{$key}; }
 return $progress;
}

# True for a zero that read_step accepted as physical: the target patch read
# all-zero again after a 25% neutral health check proved the meter responds.
sub hdr20_postcal_probe_confirmed_zero {
 my ($reading)=@_;
 return (ref($reading) eq "HASH" && $reading->{"zero_confirmed_by_reference"}) ? 1 : 0;
}

sub step_may_measure_zero {
 my ($step)=@_;
 return 0 if(!step_drives_light($step));
 my $max=0;
 my $have_drives=0;
 foreach my $key (qw(signal_r_pct signal_g_pct signal_b_pct)) {
  next if(!defined($step->{$key}));
  $have_drives=1;
  my $v=$step->{$key}+0;
  $max=$v if($v > $max);
 }
 return 0 if(!$have_drives);
 return ($max <= 5.1) ? 1 : 0;
}

sub zero_read_health_step {
 my ($config)=@_;
 my $step=patch_step("white",25,"zero_read_health",$config);
 $step->{"name"}="Zero-read meter health check 25% neutral";
 return $step;
}

# Returns 1 when a reading that the meter reported as successful is in fact an
# unusable null read and must be thrown away and re-measured.
sub invalid_null_reading {
 my ($reading,$step)=@_;
 # A 0% black patch legitimately measures zero -- never reject it.
 return 0 if(!step_drives_light($step));
 return 1 if(ref($reading) ne "HASH");
 my $Y=defined($reading->{"luminance"}) ? ($reading->{"luminance"}+0)
      : (defined($reading->{"Y"}) ? ($reading->{"Y"}+0) : undef);
 return 1 if(defined($Y) && $Y <= 0);
 my $x=defined($reading->{"x"}) ? ($reading->{"x"}+0) : undef;
 my $y=defined($reading->{"y"}) ? ($reading->{"y"}+0) : undef;
 return 1 if(defined($Y) && $Y < 0.5 && defined($x) && defined($y) && abs($x-0.333333) < 0.0002 && abs($y-0.333333) < 0.0002);
 return 0;
}

sub step_read_label {
 my ($step)=@_;
 return "patch" if(ref($step) ne "HASH");
 return $step->{"name"} if(defined($step->{"name"}) && $step->{"name"} ne "");
 return format_percent($step->{"ire"}||0)."%";
}

# Count discarded null reads in the run state so they surface after the run.
# Deliberately just a counter plus the first few patch names -- the state file
# is rewritten on every step and must stay small.
sub note_null_reading {
 my ($state,$step)=@_;
 return if(ref($state) ne "HASH");
 $state->{"null_reads"}=($state->{"null_reads"}||0)+1;
 $state->{"null_read_patches"}=[] if(ref($state->{"null_read_patches"}) ne "ARRAY");
 push @{$state->{"null_read_patches"}},step_read_label($step) if(@{$state->{"null_read_patches"}} < 8);
}

sub note_confirmed_zero_reading {
 my ($state,$step)=@_;
 return if(ref($state) ne "HASH");
 $state->{"confirmed_zero_reads"}=($state->{"confirmed_zero_reads"}||0)+1;
 $state->{"confirmed_zero_patches"}=[] if(ref($state->{"confirmed_zero_patches"}) ne "ARRAY");
 push @{$state->{"confirmed_zero_patches"}},step_read_label($step)
  if(@{$state->{"confirmed_zero_patches"}} < 8);
}

sub read_step {
 my ($config,$step,$state)=@_;
 if (!$config->{fixture_mode}) {
  my $ok=eval {PGAutomationProcessing::enforce($config,$state,$LG_3D_SETTINGS_EPOCH,\&api_json,\&log_line)};
  my $error=$@;
  write_state($state) if ref($state) eq 'HASH';
  return (undef,$error||'Unable to verify queued processing settings') if !$ok;
 }
 my $fixture=fixture_reading_for_step($step,$config);
 if($fixture) {
  $fixture->{"signal_mode"}=$config->{"signal_mode"}||"sdr";
  $fixture->{"target_gamut"}=$config->{"target_gamut"}||"bt709";
  $fixture->{"target_gamma"}=$config->{"target_gamma"}||"bt1886";
  return ($fixture,undef);
 }
 # OLED stabilization per the user's Meter Settings insertion knobs --
 # once per logical read (not per retry attempt).
 my $insert_error=apply_pattern_insert_before_read($config,$step);
 log_line("pattern insertion failed (continuing to read): ".$insert_error) if(defined($insert_error));
 my $attempts=3;
 # Bounded budget for readings the meter returns "successfully" but that are
 # unusable (see invalid_null_reading). Each discard re-enters read_step_once,
 # which POSTs a FRESH /api/meter/read. The check cannot live inside
 # read_step_once's result poll: that loop only re-GETs
 # /api/meter/read/result, which keeps handing back the same completed
 # reading, so a retry there would spin until "Meter read timed out" instead
 # of re-measuring. Discards are counted for the whole logical read, not per
 # attempt, so a dead meter cannot loop forever.
 my $max_null_discards=3;
 my $null_discards=0;
 my $last="";
 for(my $i=1;$i<=$attempts;$i++) {
  my ($reading,$error)=read_step_once($config,$step);
  while(!$error && invalid_null_reading($reading,$step)) {
   $null_discards++;
   note_null_reading($state,$step);
   my $label=step_read_label($step);
   log_line("Discarding null meter reading for ".$label." (stimulus ".format_percent($step->{"stimulus"}||0)."%, discard ".$null_discards.", re-read limit ".$max_null_discards.")");
   if($null_discards > $max_null_discards) {
    if(step_may_measure_zero($step)) {
     my $health_step=zero_read_health_step($config);
     if(ref($state) eq "HASH") {
      $state->{"message"}="Checking meter response before accepting measured zero for ".$label;
      write_state($state);
     }
     log_line("Persistent zero for deep patch ".$label."; measuring 25% neutral health check");
     my ($health_reading,$health_error)=read_step_once($config,$health_step);
     if($health_error || invalid_null_reading($health_reading,$health_step)) {
      my $detail=$health_error ? ": ".$health_error : "";
      return (undef,"Meter/display health check failed after repeated all-zero readings for ".$label.$detail);
     }
     log_line("Meter health check passed for ".$label."; restoring and confirming the target patch");
     my ($confirmed,$confirm_error)=read_step_once($config,$step);
     return (undef,$confirm_error) if($confirm_error);
     if(invalid_null_reading($confirmed,$step)) {
      $confirmed->{"measured_zero"}=json_true();
      $confirmed->{"zero_confirmed_by_reference"}=json_true();
      $confirmed->{"zero_reference_luminance"}=defined($health_reading->{"luminance"})
       ? $health_reading->{"luminance"}+0 : ($health_reading->{"Y"}||0)+0;
      note_confirmed_zero_reading($state,$step);
      log_line("Accepted confirmed physical zero for deep patch ".$label." after successful 25% neutral health check");
      $reading=$confirmed;
      last;
     }
     log_line("Recovered non-zero reading for ".$label." after the meter health check");
     $reading=$confirmed;
     last;
    }
    return (undef,"Meter returned ".$null_discards." unusable all-zero readings for ".$label." after ".$max_null_discards." re-reads; check the meter is still on the patch and awake");
   }
   if(ref($state) eq "HASH") {
    $state->{"message"}="Discarded null meter reading; re-reading ".$label." (".$null_discards."/".$max_null_discards.")";
    write_state($state);
   }
   sleep(0.4);
   ($reading,$error)=read_step_once($config,$step);
  }
  if(!$error) {
   $reading->{"signal_mode"}=$config->{"signal_mode"}||"sdr";
   $reading->{"target_gamut"}=$config->{"target_gamut"}||"bt709";
   $reading->{"target_gamma"}=$config->{"target_gamma"}||"bt1886";
   return ($reading,undef);
  }
  return (undef,$error) if($error eq "cancelled");
  $last=$error;
  $state->{"message"}="Retrying ".($step->{"name"}||"patch")." ($i/$attempts)";
  write_state($state);
  maybe_reset_meter_session_after_read_error($error);
  sleep(1+$i);
 }
 return (undef,$last||"Meter read failed");
}

sub post_check_steps {
	 my ($config)=@_;
	 my @steps;
	 my $signal_range=$config->{"pattern_signal_range"}||$config->{"signal_range"}||"1";
	 my $target_gamma=$config->{"target_gamma"}||"bt1886";
	 my $target_context=autocal3d_target_context_for(
	  $target_gamma,$config->{"signal_mode"});
	 my $max_bpc=$config->{"max_bpc"}||"";
	 my $input_max=(!defined($max_bpc) || $max_bpc eq "" || int($max_bpc) >= 10) ? 1023 : 255;
	 my @cc=(
	  ["Dark Skin",115,82,68],["Light Skin",194,150,130],["Blue Sky",98,122,157],["Foliage",87,108,67],
	  ["Blue Flower",133,128,177],["Bluish Green",103,189,170],["Orange",214,126,44],["Purplish Blue",80,91,166],
	  ["Moderate Red",193,90,99],["Purple",94,60,108],["Yellow Green",157,188,64],["Orange Yellow",224,163,46],
	  ["Blue",56,61,150],["Green",70,148,73],["Red",175,54,60],["Yellow",231,199,31],
  ["Magenta",187,86,149],["Cyan",8,133,161],["White",243,243,242],["Neutral 8",200,200,200],
  ["Neutral 6.5",160,160,160],["Neutral 5",122,122,121],["Neutral 3.5",85,85,85],["Black",52,52,52],
	 );
	 foreach my $c (@cc) {
	  my ($name,$r,$g,$b)=@{$c};
	  push @steps,{
	   kind=>"post", phase=>"post_check", level=>0, name=>"CC24 ".$name, ire=>0, stimulus=>0,
	   signal_r_pct=>$r/255*100, signal_g_pct=>$g/255*100, signal_b_pct=>$b/255*100,
	   r=>patch_code_for_8bit_value($r,$signal_range,$max_bpc),
	   g=>patch_code_for_8bit_value($g,$signal_range,$max_bpc),
	   b=>patch_code_for_8bit_value($b,$signal_range,$max_bpc),
	   target_linear_r=>target_gamma_linear($r/255,$target_gamma,$target_context),
	   target_linear_g=>target_gamma_linear($g/255,$target_gamma,$target_context),
	   target_linear_b=>target_gamma_linear($b/255,$target_gamma,$target_context),
	   input_max=>$input_max
	  };
	 }
	 foreach my $sat (25,50,75,100) {
	  my $c=patch_code_for_percent($sat,$signal_range,$max_bpc);
	  my $k=patch_code_for_percent(0,$signal_range,$max_bpc);
	  my $linear=target_gamma_linear($sat/100,$target_gamma,$target_context);
	  my @defs=(
	   ["Red",$c,$k,$k,$linear,0,0],["Green",$k,$c,$k,0,$linear,0],["Blue",$k,$k,$c,0,0,$linear],
	   ["Cyan",$k,$c,$c,0,$linear,$linear],["Magenta",$c,$k,$c,$linear,0,$linear],["Yellow",$c,$c,$k,$linear,$linear,0],
	  );
	  foreach my $d (@defs) {
	   push @steps,{
	    kind=>"post", phase=>"post_check", level=>$sat, name=>"Sat ".$d->[0]." $sat%", ire=>$sat, stimulus=>$sat,
	    signal_r_pct=>($d->[4] > 0 ? $sat : 0), signal_g_pct=>($d->[5] > 0 ? $sat : 0), signal_b_pct=>($d->[6] > 0 ? $sat : 0),
	    r=>$d->[1], g=>$d->[2], b=>$d->[3],
	    target_linear_r=>$d->[4], target_linear_g=>$d->[5], target_linear_b=>$d->[6],
	    input_max=>$input_max
	   };
	  }
	 }
	 return @steps;
}

# --- Fine tune of a saved 3D LUT ------------------------------------
# Colours measured through the LUT that is on the TV, brightest channel at a
# fixed level so the reads stay clear of the panel's peak and its near-black.
# The standard set covers the levels where most errors are. The thorough one
# (fine_tune_thorough) also measures dim colours, and more of the hues between
# the main ones: a panel does not behave the same at 25% as it does at 75%.
sub fine_tune_steps {
 my ($config)=@_;
 my $hdr=lc($config->{"signal_mode"}||"") eq "hdr10" ? 1 : 0;
 my $thorough=$config->{"fine_tune_thorough"} ? 1 : 0;
 my $range=$config->{"pattern_signal_range"}||$config->{"signal_range"}||"1";
 my $max_bpc=$config->{"max_bpc"}||"";
 my $input_max=(!defined($max_bpc) || $max_bpc eq "" || int($max_bpc) >= 10) ? 1023 : 255;
 my $container=$hdr ? "bt2020" : sanitize_target_gamut($config->{"target_gamut"},"sdr");
 my $m=rgb_to_xyz_matrix_for_gamut($container);
 my $inv=matrix3_inverse($m) or die "Unable to resolve the fine tune colour targets\n";
 my $primaries=rgb_to_xyz_matrix_for_gamut($hdr ? "p3d65" : $container);
 my ($wx,$wy)=autocal3d_target_white_xy();
 my $gamma=$config->{"target_gamma"}||"bt1886";
 my $context=$hdr ? undef : autocal3d_target_context_for($gamma,"sdr");
 # HDR10 levels in cd/m2: 38% and 50% PQ, and a bright one a little above
 # half of the white this TV reaches (known once white has been read).
 my $white_y=$config->{"fine_tune_white_y"}||690;
 my $middle=pq_decode_normalized(0.5)*10000;
 my @levels=$hdr ? ({ nits=>pq_decode_normalized(0.38)*10000, name=>" low", sat=>[50,100] },
  { nits=>$middle, name=>"", sat=>[25,50,75,100] })
  : ({ nits=>target_gamma_linear(0.75,$gamma,$context), name=>"", sat=>[25,50,75,100] },
   { nits=>target_gamma_linear(0.40,$gamma,$context), name=>" low", sat=>[100] });
 # "between" lists the saturations of the hues between the main ones.
 $levels[0]{"between"}=[$hdr ? 50 : 25];
 my $bright=0.56*$white_y;
 if($thorough && $hdr) {
  # 25%, 38%, 50% and 75% PQ. Most sets cannot show 75%, so the last level
  # stops a little above half of the white this one reaches.
  @levels=({ nits=>pq_decode_normalized(0.25)*10000, name=>" dim", sat=>[50,100], between=>[50] },
   { nits=>pq_decode_normalized(0.38)*10000, name=>" low", sat=>[50,100], golden=>1 },
   { nits=>$middle, name=>"", sat=>[25,50,75,100], between=>[50,100], golden=>1 });
  my $top=pq_decode_normalized(0.75)*10000;
  $bright=$top if($bright > $top);
 } elsif($thorough) {
  @levels=map { { nits=>target_gamma_linear($_->[0]/100,$gamma,$context), name=>" ($_->[0]% level)", sat=>$_->[1], between=>$_->[1] } }
   ([25,[33,67,100]],[50,[50,100]],[75,[33,67,100]]);
 } elsif($hdr) {
  $levels[$_]{"golden"}=1 foreach(0,1);
 }
 push @levels,{ nits=>$bright, name=>" bright", sat=>[50,100], ($thorough ? (between=>[50,100],golden=>1) : ()) } if($hdr && $bright > 1.5*$middle);
 # Some sets (seen on a C2) lose a quarter of the light at once when a red or an
 # orange reaches the edge of the gamut. Just inside it they behave like the
 # colours before, and nearly all real colours lie there. So red and orange are
 # also read at 97%, or everything on the way to the edge would be raised by
 # what only the edge needs.
 my $edge=sub {
  my ($name,$sats)=@_;
  return @{$sats} if(!$hdr || $name !~ /^(?:Red|Orange)$/ || !grep { $_ == 100 } @{$sats});
  return sort { $a <=> $b } (@{$sats},97);
 };
 my $code_step=sub {
  my ($name,$kind,$linear)=@_;
  my @pct=map {
   my $v=clamp($_,0,$hdr ? 10000 : 1);
   $hdr ? 100*pq_encode_normalized($v) : 100*fine_tune_signal_for_linear($v,$gamma,$context);
  } @{$linear};
  my @code=map { patch_code_for_percent($_,$range,$max_bpc) } @pct;
  my ($top)=sort { $b <=> $a } @pct;
  return { kind=>$kind, level=>$top, phase=>"fine_tune", name=>$name, ire=>int($top+0.5), stimulus=>$top,
   signal_r_pct=>$pct[0], signal_g_pct=>$pct[1], signal_b_pct=>$pct[2],
   r=>$code[0], g=>$code[1], b=>$code[2], linear=>$linear,
   input_max=>$input_max, pattern_signal_range=>"$range", signal_range=>"$range" };
 };
 my @steps;
 if($hdr) {
  push @steps,$code_step->("Peak white","white",[10000,10000,10000]);
  push @steps,$code_step->("Grey","grey",[$middle,$middle,$middle]);
 } else {
  push @steps,$code_step->("White","white",[1,1,1]);
 }
 my @colours=(["Red",1,0,0],["Green",0,1,0],["Blue",0,0,1],["Cyan",0,1,1],["Magenta",1,0,1],["Yellow",1,1,0]);
 foreach my $c (@colours) {
  my ($name,@on)=@{$c};
  my $xyz=matrix3_vector_multiply($primaries,\@on);
  my $sum=$xyz->[0]+$xyz->[1]+$xyz->[2];
  for my $l (0..$#levels) { foreach my $sat ($levels[$l]{"name"} eq " dim" ? @{$levels[$l]{"sat"}} : $edge->($name,$levels[$l]{"sat"})) {
   my $x=$wx+($xyz->[0]/$sum-$wx)*$sat/100;
   my $y=$wy+($xyz->[1]/$sum-$wy)*$sat/100;
   my $linear=matrix3_vector_multiply($inv,[$x/$y,1,(1-$x-$y)/$y]);
   my ($top)=sort { $b <=> $a } @{$linear};
   push @steps,$code_step->("$name $sat%".$levels[$l]{"name"},"colour",[ map { my $v=$_/$top*$levels[$l]{"nits"}; $v < 0 ? 0 : $v } @{$linear} ]);
   $steps[-1]{"level_index"}=$l;
   $steps[-1]{"level_nits"}=$levels[$l]{"nits"};
   $steps[-1]{"pale"}=1 if($sat <= 50 && $levels[$l]{"name"} ne " bright");
  }}
 }
 {
  # The hues between the main ones. In the standard set they are pale like most
  # real pictures; which saturation and level help most was measured for each
  # signal.
  my $half=0.5**($hdr ? 2.2 : 2.4);
  foreach my $c (["Orange",1,$half,0],["Yellow green",$half,1,0],["Blue green",0,1,$half],["Azure",0,$half,1],["Violet",$half,0,1],["Rose",1,0,$half]) {
   my ($name,@on)=@{$c};
   my $xyz=matrix3_vector_multiply($primaries,\@on);
   my $sum=$xyz->[0]+$xyz->[1]+$xyz->[2];
   for my $l (0..$#levels) { foreach my $sat ($edge->($name,$levels[$l]{"between"}||[])) {
    my ($x,$y)=($wx+($xyz->[0]/$sum-$wx)*$sat/100,$wy+($xyz->[1]/$sum-$wy)*$sat/100);
    my $linear=matrix3_vector_multiply($inv,[$x/$y,1,(1-$x-$y)/$y]);
    my ($top)=sort { $b <=> $a } @{$linear};
    push @steps,$code_step->("$name $sat%".$levels[$l]{"name"},"colour",[ map { my $v=$_/$top*$levels[$l]{"nits"}; $v < 0 ? 0 : $v } @{$linear} ]);
    $steps[-1]{"level_index"}=$l;
    $steps[-1]{"level_nits"}=$levels[$l]{"nits"};
    $steps[-1]{"pale"}=1 if($sat <= 50 && $levels[$l]{"name"} ne " bright");
   }}
  }
 }
 if($hdr) {
  # Golden yellow, where gold, wood and sunlight lie. It needs clearly less red
  # than the orange and yellow around it suggest.
  my $xyz=matrix3_vector_multiply($primaries,[1,0.78**2.2,0]);
  my $sum=$xyz->[0]+$xyz->[1]+$xyz->[2];
  my ($x,$y)=($wx+($xyz->[0]/$sum-$wx)*0.85,$wy+($xyz->[1]/$sum-$wy)*0.85);
  my $linear=matrix3_vector_multiply($inv,[$x/$y,1,(1-$x-$y)/$y]);
  my ($top)=sort { $b <=> $a } @{$linear};
  for my $l (grep { $levels[$_]{"golden"} } (0..$#levels)) {
   push @steps,$code_step->("Golden yellow 85%".$levels[$l]{"name"},"colour",[ map { my $v=$_/$top*$levels[$l]{"nits"}; $v < 0 ? 0 : $v } @{$linear} ]);
   $steps[-1]{"level_index"}=$l;
   $steps[-1]{"level_nits"}=$levels[$l]{"nits"};
   $steps[-1]{"accent"}=1;
  }
  # Bright patches warm the panel, and for some minutes after them it shows dim
  # patches too bright, the dimmer the more. So the levels are read from bright
  # to dim, and each one starts with a grey of its own to judge it by.
  my @ordered=splice(@steps,0,2);
  foreach my $l (reverse(0..$#levels)) {
   my $nits=$levels[$l]{"nits"};
   if($nits < $middle || ($nits == $middle && $l < $#levels)) {
    push @ordered,$code_step->("Grey".($levels[$l]{"name"}||" middle"),"level_grey",[$nits,$nits,$nits]);
    $ordered[-1]{"level_index"}=$l;
    $ordered[-1]{"level_nits"}=$nits;
   }
   push @ordered,grep { $_->{"level_index"} == $l } @steps;
  }
  @steps=@ordered;
 }
 return @steps;
}

# Signal (0..1) that produces a linear target, by bisection on the same
# transfer function the LUT is built with.
sub fine_tune_signal_for_linear {
 my ($linear,$gamma,$context)=@_;
 return 0 if($linear <= 0);
 return 1 if($linear >= 1);
 my ($lo,$hi)=(0,1);
 for(1..40) {
  my $mid=($lo+$hi)/2;
  if(target_gamma_linear($mid,$gamma,$context) < $linear) { $lo=$mid; } else { $hi=$mid; }
 }
 return ($lo+$hi)/2;
}

# Set the white this LUT was made for. LUTs saved since the white is recorded
# say so. For older ones the calibrated greys show it: they sit on either D65
# or the white selected on the page. Returns true when the white changed.
sub fine_tune_choose_white {
 my ($config,$x,$y)=@_;
 my @now=autocal3d_target_white_xy();
 my $saved=$config->{"fine_tune_white"};
 my @choices=(ref($saved) eq "ARRAY" && @{$saved} == 2) ? ([ map { $_+0 } @{$saved} ]) : ([@now],[0.3127,0.3290]);
 my ($best)=sort { ($a->[0]-$x)**2+($a->[1]-$y)**2 <=> ($b->[0]-$x)**2+($b->[1]-$y)**2 } @choices;
 return 0 if(abs($best->[0]-$now[0]) < 0.00005 && abs($best->[1]-$now[1]) < 0.00005);
 my $d65=(abs($best->[0]-0.3127) < 0.00005 && abs($best->[1]-0.3290) < 0.00005) ? 1 : 0;
 $config->{"custom_d65_enabled"}=json_bool(!$d65);
 ($config->{"target_white_x"},$config->{"target_white_y"})=map { sprintf("%.4f",$_) } @{$best};
 autocal3d_set_target_white($config);
 return 1;
}

# --- The live cube on the page ------------------------------------------------
# lut_build is all the page needs to draw the 3D LUT while it is made:
# grid   the LUT that is on the TV or on its way there, 9 points per axis, red
#        fastest, three hex digits per channel; empty means an untouched cube
# points the measured colours at their place in the cube (0 to 1 per channel),
#        then 1 once read and its dE2000 through the LUT where there is one
# now    index of the colour being read, or -1
our $LUT_BUILD_STEPS=9;
our %FINE_TUNE_SHOWN;
sub lut_build_grid {
 my ($payload)=@_;
 return "" if(ref($payload) ne "ARRAY");
 my $n=int((@{$payload}/3)**(1/3)+0.5);
 return "" if($n < 2 || $n**3*3 != @{$payload});
 my @at=map { int($_*($n-1)/($LUT_BUILD_STEPS-1)+0.5) } (0..$LUT_BUILD_STEPS-1);
 my $grid="";
 foreach my $b (@at) { foreach my $g (@at) { foreach my $r (@at) {
  my $i=(($b*$n+$g)*$n+$r)*3;
  $grid.=sprintf("%03x%03x%03x",map { clamp(int($_||0),0,4095) } @{$payload}[$i..$i+2]);
 }}}
 return $grid;
}

# $done maps the names of colours already read to their dE2000, or to undef for
# one that has none (a profile reading, white or a grey).
sub lut_build_points {
 my ($state,$steps,$position,$done,$now)=@_;
 my $cube=($state->{"lut_build"}||={ grid=>"" });
 my @points;
 $cube->{"now"}=-1;
 foreach my $step (@{$steps}) {
  my $name=$step->{"name"};
  $cube->{"now"}=scalar(@points) if(defined($now) && $name eq $now);
  my @point=map { sprintf("%.3f",clamp($_,0,1))+0 } @{$position->($step)};
  push @point,exists($done->{$name}) ? 1 : 0;
  push @point,sprintf("%.2f",$done->{$name})+0 if(defined($done->{$name}));
  push @points,\@point;
 }
 $cube->{"points"}=\@points;
}

sub lut_build_signal { return [ map { ($_[0]->{$_}||0)/100 } qw(signal_r_pct signal_g_pct signal_b_pct) ]; }

# What reaches the LUT: the signal itself in SDR, and in HDR10 the light after
# the TV's tone curve, on a 2.2 power curve that ends at its white.
sub fine_tune_lut_signal {
 my ($config,$step)=@_;
 return lut_build_signal($step) if(lc($config->{"signal_mode"}||"") ne "hdr10");
 my $white_y=$config->{"fine_tune_white_y"}||690;
 return [ map { clamp($_/$white_y,0,1)**(1/2.2) } @{$step->{"linear"}} ];
}

# Measure the set through the LUT now on the TV and score it.
# $keep holds rows by name that this LUT cannot have moved. They are carried
# over with their last reading; white and grey are always read.
sub fine_tune_measure {
 my ($config,$state,$round,$label,$keep)=@_;
 $keep={} if(ref($keep) ne "HASH");
 my $hdr=lc($config->{"signal_mode"}||"") eq "hdr10" ? 1 : 0;
 my @steps=fine_tune_steps($config);
 my $ft=$state->{"fine_tune"};
 my $m=rgb_to_xyz_matrix_for_gamut($hdr ? "bt2020" : $config->{"target_gamut"});
 my ($wx,$wy)=autocal3d_target_white_xy();
 my $unit=autocal_xy_to_xyz_unit($wx,$wy);
 my ($white_y,$grey_y)=(0,0);
 my %level_scale;
 my @rows;
 # Colours keep the result they had until they are read again.
 my $shown=\%FINE_TUNE_SHOWN;
 my $count=0;
 for(my $i=0;$i<@steps;$i++) {
  die "cancelled\n" if(cancelled());
  my $step=$steps[$i];
  if($step->{"kind"} eq "colour" && $keep->{$step->{"name"}}) {
   my $row={ %{$keep->{$step->{"name"}}}, carried=>1 };
   delete $row->{"weight"};
   push @rows,$row;
   next;
  }
  # A level grey is only needed when a colour of its level is read.
  my $needed=sub {
   my ($s)=@_;
   return !$keep->{$s->{"name"}} if($s->{"kind"} eq "colour");
   return 1 if($s->{"kind"} ne "level_grey");
   return scalar(grep { $_->{"kind"} eq "colour" && $_->{"level_index"} == $s->{"level_index"} && !$keep->{$_->{"name"}} } @steps) ? 1 : 0;
  };
  next if(!$needed->($step));
  my $total=scalar(grep { $needed->($_) } @steps);
  $count++;
  $state->{"phase"}="fine_tune_measure";
  $state->{"current_step"}=$count;
  $state->{"total_steps"}=$total;
  $state->{"current_name"}="Fine tune: $label";
  $state->{"message"}="$label $count/$total - ".$step->{"name"};
  $ft->{"stage"}=$round ? "check" : "measure";
  $ft->{"round"}=$round;
  $ft->{"current"}=$count;
  $ft->{"total"}=$total;
  $ft->{"patch"}=$step->{"name"};
  lut_build_points($state,\@steps,sub { fine_tune_lut_signal($config,$_[0]) },$shown,$step->{"name"});
  write_state($state);
  my ($reading,$error)=read_step($config,$step,$state);
  die "$error\n" if($error);
  my $xyz=reading_xyz($reading);
  die "The reading for ".$step->{"name"}." is not usable\n" if(!$xyz || ($xyz->[1]||0) <= 0);
  $shown->{$step->{"name"}}=undef;
  if($step->{"kind"} eq "white" || $step->{"kind"} eq "grey") {
   my $sum=$xyz->[0]+$xyz->[1]+$xyz->[2];
   my ($x,$y)=($xyz->[0]/$sum,$xyz->[1]/$sum);
   if($step->{"kind"} eq "white") {
    $white_y=$xyz->[1];
    $config->{"low_light_expected_white_y"}=$white_y+0;
    # The bright level depends on the white this TV reaches. White is always
    # the first patch, so the colour patches can still be rebuilt.
    if($hdr && !$round) { $config->{"fine_tune_white_y"}=$white_y+0; @steps=fine_tune_steps($config); }
   }
   $grey_y=$xyz->[1] if($step->{"kind"} eq "grey");
   # Colour errors are judged against the target white. When the greys are
   # nowhere near it, the TV is not in the calibrated state this LUT needs.
   if($hdr ? $step->{"kind"} eq "grey" : 1) {
    # The colours have to be aimed at the white this LUT was made for, which
    # may not be the one selected on the page now. White and grey patches do
    # not depend on it, so the colour patches can still be rebuilt here.
    if(!$round && fine_tune_choose_white($config,$x,$y)) {
     ($wx,$wy)=autocal3d_target_white_xy();
     $unit=autocal_xy_to_xyz_unit($wx,$wy);
     $m=rgb_to_xyz_matrix_for_gamut($hdr ? "bt2020" : $config->{"target_gamut"});
     @steps=fine_tune_steps($config);
    }
    $ft->{"white"}={ target_x=>$wx+0, target_y=>$wy+0, measured_x=>$x+0, measured_y=>$y+0 };
    log_line(sprintf("fine tune white: target x %.4f y %.4f, measured x %.4f y %.4f",$wx,$wy,$x,$y));
    die sprintf("%s measures x %.4f, y %.4f but the target white of this LUT is x %.4f, y %.4f. Restore the greyscale (1D LUT) calibration it was made with, then fine tune again.\n",
     $step->{"name"},$x,$y,$wx,$wy)
     if(abs($x-$wx) > 0.010 || abs($y-$wy) > 0.010);
   }
   next;
  }
  if($step->{"kind"} eq "level_grey") {
   $level_scale{$step->{"level_index"}}=$xyz->[1]/$step->{"level_nits"};
   log_line(sprintf("fine tune %s: %s reads %.3f, %+.1f%%",$label,$step->{"name"},$xyz->[1],100*($level_scale{$step->{"level_index"}}-1)));
   next;
  }
  # Targets follow the brightness the greys really have, so a tone curve that
  # sits slightly high or low is not mistaken for a colour error.
  my $scale=$hdr ? ($level_scale{$step->{"level_index"}} || $grey_y/(pq_decode_normalized(0.5)*10000)) : $white_y;
  push @rows,{ name=>$step->{"name"}, measured=>[@{$xyz}],
   signal=>fine_tune_lut_signal($config,$step),
   level=>$step->{"level_index"}, ($hdr ? (light=>$step->{"linear"},peak=>$step->{"level_nits"}) : ()),
   pale=>$step->{"pale"} ? 1 : 0, ($step->{"accent"} ? (accent=>1) : ()),
   target=>[ map { $_*$scale } @{matrix3_vector_multiply($m,$step->{"linear"})} ] };
  $shown->{$step->{"name"}}=delta_e_2000_xyz($xyz,$rows[-1]{"target"},[ map { $_*$white_y } @{$unit} ]);
 }
 lut_build_points($state,\@steps,sub { fine_tune_lut_signal($config,$_[0]) },$shown);
 my $white=[ map { $_*$white_y } @{$unit} ];
 $_->{"white"}||=$white foreach(@rows);
 my $score=PGLutFineTune::score_readings(\@rows,$white);
 die "Unable to score the fine tune readings\n" if(!$score);
 # Pale colours are most of a real picture, so they are also judged apart.
 my @pale=map { $_->{"delta_e_2000"} } grep { $_->{"pale"} } @rows;
 if(@pale) {
  $score->{"pale"}=0;
  $score->{"pale"}+=$_/@pale foreach(@pale);
  log_line(sprintf("fine tune %s: pale colours average dE2000 %.3f",$label,$score->{"pale"}));
 }
 log_line(sprintf("fine tune %s: average dE2000 %.3f, highest %.3f (white %.2f, grey %.2f)",
  $label,$score->{"mean"},$score->{"max"},$white_y,$grey_y));
 log_line("fine tune read ".join(" ",$_->{"name"},"measured",map({sprintf("%.4f",$_)} @{$_->{"measured"}}),
  "target",map({sprintf("%.4f",$_)} @{$_->{"target"}}),sprintf("dE2000 %.3f",$_->{"delta_e_2000"}))) foreach(grep { !$_->{"carried"} } @rows);
 return { rows=>\@rows, score=>$score, white=>$white, white_y=>$white_y, scale=>($hdr ? $grey_y/(pq_decode_normalized(0.5)*10000) : 1) };
}

# Next LUT from the readings taken through $lut. Returns a new
# {payload,cube,...} or undef when no correction can be worked out.
sub fine_tune_correct {
 my ($config,$lut,$measured,$gain)=@_;
 my $n=$lut->{"payload_size"};
 my $span=$lut->{"neutral_span"};
 my $gexp=$lut->{"gexp"};
 foreach my $row (@{$measured->{"rows"}}) {
  $row->{"drive"}=[ map { $_**$gexp } @{PGLutFineTune::sample_lut($lut->{"payload"},$n,$row->{"signal"})} ];
 }
 if($lut->{"hdr"}) {
  my $container=rgb_to_xyz_matrix_for_gamut("bt2020");
  my $p3=matrix3_inverse(rgb_to_xyz_matrix_for_gamut("p3d65")) or return undef;
  my $corr=PGLutFineTune::hdr_correction($measured->{"rows"},matrix3_multiply($p3,$container),$gain,$measured->{"white"}) or return undef;
  my @y=map { $_*$measured->{"scale"} } @{$container->[1]};
  my @fixed=($corr,$gexp,$config->{"fine_tune_white_y"},\@y,$span);
  return { %{$lut},
   payload=>PGLutFineTune::apply_hdr_correction($lut->{"payload"},$n,"r_fastest",@fixed),
   cube=>PGLutFineTune::apply_hdr_correction($lut->{"cube"},$lut->{"cube_size"},"r_slowest",@fixed) };
 }
 my $corr=PGLutFineTune::sdr_correction($measured->{"rows"},$gain,$measured->{"white"},$config->{"fine_tune_thorough"} ? 1 : undef) or return undef;
 my $m=rgb_to_xyz_matrix_for_gamut($config->{"target_gamut"});
 my $gamma=$config->{"target_gamma"}||"bt1886";
 my $context=autocal3d_target_context_for($gamma,"sdr");
 my %linear;
 my $target_y=sub {
  my @l=map { $linear{$_}//=target_gamma_linear($_,$gamma,$context) } @_;
  return $measured->{"white_y"}*($m->[1][0]*$l[0]+$m->[1][1]*$l[1]+$m->[1][2]*$l[2]);
 };
 return { %{$lut},
  payload=>PGLutFineTune::apply_sdr_correction($lut->{"payload"},$n,"r_fastest",$corr,$gexp,$target_y,$span),
  cube=>PGLutFineTune::apply_sdr_correction($lut->{"cube"},$lut->{"cube_size"},"r_slowest",$corr,$gexp,$target_y,$span) };
}

# Rows the new LUT leaves where they are, by name: their LUT output changes by
# less than the meter can tell apart. Reading them again would only add noise.
# A colour left out because the last correction made it worse is always read:
# it moved in a way the LUT did not predict.
sub fine_tune_unmoved {
 my ($measured,$lut)=@_;
 my $fit=PGLutFineTune::fit_response($measured->{"rows"}) or return {};
 my %keep;
 foreach my $row (@{$measured->{"rows"}}) {
  next if(defined($row->{"weight"}) && $row->{"weight"} == 0);
  my $drive=PGLutFineTune::sample_lut($lut->{"payload"},$lut->{"payload_size"},$row->{"signal"});
  my $move=matrix3_vector_multiply(PGLutFineTune::row_response($fit,$row),[ map { $drive->[$_]**$lut->{"gexp"}-$row->{"drive"}[$_] } (0..2) ]);
  my $de=delta_e_2000_xyz([ map { my $v=$row->{"measured"}[$_]+$move->[$_]; $v > 1e-6 ? $v : 1e-6 } (0..2) ],$row->{"measured"},$measured->{"white"});
  $keep{$row->{"name"}}=$row if(defined($de) && $de < 0.1);
 }
 return \%keep;
}

# How far the colours moved compared with what the correction asked for. About
# 100% means the TV uses the LUT the way the correction assumes. The number is
# only logged: a round is kept or thrown away on its measured errors.
sub fine_tune_log_response {
 my ($before,$lut,$after,$round)=@_;
 my $fit=PGLutFineTune::fit_response($before->{"rows"}) or return;
 my %now=map { $_->{"name"} => $_->{"measured"} } grep { !$_->{"carried"} } @{$after->{"rows"}};
 my ($got,$asked)=(0,0);
 my @each;
 foreach my $row (@{$before->{"rows"}}) {
  my $m=$now{$row->{"name"}} or next;
  my $y=$row->{"target"}[1] or next;
  my $drive=PGLutFineTune::sample_lut($lut->{"payload"},$lut->{"payload_size"},$row->{"signal"});
  my @change=map { $drive->[$_]**$lut->{"gexp"}-$row->{"drive"}[$_] } (0..2);
  my $want=matrix3_vector_multiply(PGLutFineTune::row_response($fit,$row),\@change);
  my ($g,$a)=(0,0);
  for my $c (0..2) { my $w=$want->[$c]/$y; $a+=$w*$w; $g+=$w*($m->[$c]-$row->{"measured"}[$c])/$y; }
  $got+=$g; $asked+=$a;
  push @each,sprintf("%s %.0f%%",$row->{"name"},100*$g/$a) if($a > 0.0004);
 }
 return if($asked <= 1e-6);
 log_line(sprintf("fine tune correction %d: colours moved %.0f%% of what was asked%s",$round,100*$got/$asked,@each ? " (".join(", ",@each).")" : ""));
}

# A run that starts from the generator's idle screen changes the HDMI signal
# with its first pattern, and for a few seconds the TV answers a request for
# calibration mode with a driver error. Nothing has been written at that point,
# so ask again. Any other failure is returned as it is.
our $CAL_START_WAIT_S=5;
sub upload_3d_lut_when_ready {
 my ($state,$request)=@_;
 my $response;
 foreach my $attempt (1..3) {
  $response=api_json("POST","/api/lg/3d-lut/upload",$request,240);
  last if($attempt == 3 || ref($response) ne "HASH" || $request->{"calibration_mode_active"});
  last if(!$response->{"cal_start_explicit_rejection"} || ($response->{"message"}||"") !~ /driver error/i);
  log_line("3D LUT upload: the TV is not ready for calibration mode yet, trying again in ".$CAL_START_WAIT_S." s");
  $state->{"message"}="Waiting for the TV to settle on the signal";
  write_state($state);
  select(undef,undef,undef,$CAL_START_WAIT_S);
  die "cancelled\n" if(cancelled());
 }
 return $response;
}

# Write one LUT to the TV and require it to be confirmed.
sub fine_tune_upload {
 my ($config,$state,$path,$label)=@_;
 local $LG_3D_HOLD_CANCEL=1;
 $state->{"phase"}="fine_tune_upload";
 $state->{"current_name"}="Fine tune: $label";
 $state->{"message"}=$label;
 $state->{"fine_tune"}{"stage"}="upload";
 write_state($state);
 my $probe=ref($state->{"upload_probe"}) eq "HASH" ? $state->{"upload_probe"} : {};
 my $r=api_json("POST","/api/lg/3d-lut/upload",{
  picture_mode => $config->{"picture_mode"}||"",
  signal_mode => $config->{"signal_mode"}||"",
  payload_path => $path,
  upload_command => $probe->{"upload_command"}||"",
  get_command => $probe->{"get_command"}||"",
  helper_timeout => 220,
  api_timeout => 240,
 },240);
 preserve_unconfirmed_lg_calibration_session($state,$r,"3D LUT write");
 my $ok=(ref($r) eq "HASH" && ($r->{"status"}||"") eq "ok" && $r->{"upload_verified"}) ? 1 : 0;
 log_line("fine tune upload ($label): ".($ok ? ($r->{"readback_unavailable"} ? "written, this set cannot read it back" : "verified") : "failed: ".((ref($r) eq "HASH" ? $r->{"message"} : "")||"no response")));
 die((((ref($r) eq "HASH") ? $r->{"message"} : "")||"The TV did not confirm the 3D LUT")."\n") if(!$ok);
}

# Tune the saved LUT that the run has just loaded on the TV. Each round
# corrects the best LUT so far, loads it and measures it again. A round that
# does not measure better is thrown away, so the TV always ends on the best
# LUT that was measured, which may be the original.
sub run_fine_tune {
 my ($config,$state,$export,$cube_u16,$payload_u16,$cube_size,$payload_size)=@_;
 my $hdr=lc($config->{"signal_mode"}||"") eq "hdr10" ? 1 : 0;
 my $max_rounds=2;
 my $good_enough=0.5;
 my $standalone=$config->{"fine_tune_only"} ? 1 : 0;
 my $original=$standalone ? "original LUT" : "first LUT";
 my $ft=$state->{"fine_tune"}={ standalone=>json_bool($standalone), stage=>"measure", round=>0, max_rounds=>$max_rounds,
  source=>$config->{"fine_tune_source"}||"", scores=>[] };
 my $gamma=lc($config->{"target_gamma"}||"");
 my $lut={ payload=>$payload_u16, payload_size=>$payload_size, cube=>$cube_u16, cube_size=>$cube_size,
  neutral_span=>($config->{"fine_tune_neutral_guard"} ? 1 : 0),
  gexp=>(($gamma eq "2.2" || $gamma eq "srgb") ? 2.2 : 2.4) };
 if($hdr) { $lut->{"hdr"}=1; $lut->{"gexp"}=2.2; }
 my $best={ lut=>$lut, export=>$export, round=>0 };
 %FINE_TUNE_SHOWN=();
 ($state->{"lut_build"}||={})->{"grid"}=lut_build_grid($payload_u16);
 $best->{"measured"}=fine_tune_measure($config,$state,0,$standalone ? "Measuring the saved LUT" : "Measuring colours through the first LUT");
 my $first=$best->{"measured"}{"score"};
 $ft->{"before"}=$first;
 push @{$ft->{"scores"}},{ round=>0, mean=>$first->{"mean"}, max=>$first->{"max"}, kept=>json_true() };
 my $on_tv=0;
 my $stopped=0;
 my $failure="";
 # The highest error must not go up either. A correction that improves the
 # average but makes the worst colour worse is thrown away and tried once more
 # with the colours that got worse left as they were.
 my $held=0;
 for(my $round=1;$round<=$max_rounds;$round++) {
  my $score=$best->{"measured"}{"score"};
  # A good average can still hide a few colours that are clearly off. The next
  # correction reads only the colours it moves, so it costs little to try.
  last if($score->{"mean"} <= $good_enough && $score->{"max"} <= 1);
  my $tried;
  my $ok=eval {
   $state->{"phase"}="fine_tune_correct";
   $state->{"current_name"}="Fine tune: correcting the LUT";
   $state->{"message"}="Working out correction $round";
   $ft->{"stage"}="correct"; $ft->{"round"}=$round;
   write_state($state);
   blank_display_for_solve($config,$state);
   my $next=fine_tune_correct($config,$best->{"lut"},$best->{"measured"},($round == 1 || $held) ? 1 : 0.7);
   die "No correction could be worked out from these readings\n" if(!$next);
   die "cancelled\n" if(cancelled());
   # File names carry a one-second time stamp; never overwrite the last one.
   sleep(1.1);
   my $model={ method=>"finetune", signal_mode=>$config->{"signal_mode"}, target_gamut=>$hdr ? "bt2020" : $config->{"target_gamut"},
    target_gamma=>$config->{"target_gamma"}, signal_gamma=>$config->{"target_gamma"}, neutral_axis_source=>"fine_tune",
    neutral_neighborhood_identity_enabled=>$config->{"fine_tune_neutral_guard"} ? 1 : 0 };
   $tried={ lut=>$next, round=>$round, export=>export_lut($next->{"cube"},$next->{"payload"},$model,$config,$cube_size) };
   $on_tv=$round;
   $state->{"lut_build"}{"grid"}=lut_build_grid($next->{"payload"});
   fine_tune_upload($config,$state,$tried->{"export"}{"payload_path"},"Loading correction $round on the TV");
   my $keep=fine_tune_unmoved($best->{"measured"},$next);
   my $colours=scalar(@{$best->{"measured"}{"rows"}});
   log_line(sprintf("fine tune correction %d: moves %d of %d colours, reading those",$round,$colours-scalar(keys %{$keep}),$colours));
   $tried->{"measured"}=fine_tune_measure($config,$state,$round,"Checking correction $round",$keep);
   eval { fine_tune_log_response($best->{"measured"},$next,$tried->{"measured"},$round); };
   1;
  };
  my $error=$ok ? "" : ($@||"Fine tune failed");
  $error=~s/\s+$//;
  if(!$ok) {
   fine_tune_discard($tried);
   die "$error\n" if(lg_calibration_end_retry_forbidden($state));
   $stopped=1 if($error =~ /^cancelled$/i);
   $failure=$error if(!$stopped);
   last;
  }
  my $new=$tried->{"measured"}{"score"};
  my $gain=$score->{"mean"}-$new->{"mean"};
  # Two reads of the same colour differ by a few hundredths.
  my $higher=$new->{"max"} > $score->{"max"}+0.05 ? 1 : 0;
  my $paler=(defined($score->{"pale"}) && defined($new->{"pale"}) && $new->{"pale"} > $score->{"pale"}+0.05) ? 1 : 0;
  my $better=($gain > 0.02 && !$higher && !$paler) ? 1 : 0;
  push @{$ft->{"scores"}},{ round=>$round, mean=>$new->{"mean"}, max=>$new->{"max"}, kept=>json_bool($better),
   ($higher ? (higher_max=>json_true()) : ()), ($paler ? (worse_pale=>json_true()) : ()) };
  write_state($state);
  if(!$better) {
   fine_tune_discard($tried);
   # The next correction starts from the best LUT, so show its results again.
   $FINE_TUNE_SHOWN{$_->{"name"}}=$_->{"delta_e_2000"} foreach(@{$best->{"measured"}{"rows"}});
   last if($held || $gain <= 0.02);
   my %was=map { $_->{"name"} => $_->{"delta_e_2000"} } @{$best->{"measured"}{"rows"}};
   my %now=map { $_->{"name"} => $_->{"delta_e_2000"} } @{$tried->{"measured"}{"rows"}};
   my @worse=grep { defined($now{$_}) && $now{$_} > $was{$_}+0.1 } sort keys %was;
   last if(!@worse);
   log_line(sprintf("fine tune: the highest error went from %.2f to %.2f%s, trying again without %s",$score->{"max"},$new->{"max"},($paler ? sprintf(" and the pale colours from %.2f to %.2f",$score->{"pale"},$new->{"pale"}) : ""),join(", ",@worse)));
   my %skip=map { $_=>1 } @worse;
   $_->{"weight"}=$skip{$_->{"name"}} ? 0 : 1 foreach(@{$best->{"measured"}{"rows"}});
   $held=1;
   $max_rounds=$round+1;
   next;
  }
  fine_tune_discard($best) if($best->{"round"});
  $best=$tried;
  last if($gain < 0.1*$score->{"mean"});
 }
 $LG_3D_HOLD_CANCEL=1 if($stopped);
 # Put the best measured LUT back when something else is on the TV.
 if($on_tv != $best->{"round"}) {
  $ft->{"restoring"}=json_true();
  $FINE_TUNE_SHOWN{$_->{"name"}}=$_->{"delta_e_2000"} foreach(@{$best->{"measured"}{"rows"}});
  $state->{"lut_build"}{"grid"}=lut_build_grid($best->{"lut"}{"payload"});
  lut_build_points($state,[fine_tune_steps($config)],sub { fine_tune_lut_signal($config,$_[0]) },\%FINE_TUNE_SHOWN);
  fine_tune_upload($config,$state,$best->{"export"}{"payload_path"},
   $best->{"round"} ? "Putting back correction ".$best->{"round"} : "Putting back the $original");
  $ft->{"restoring"}=json_false();
 }
 blank_display_for_solve($config,$state);
 my $final=$best->{"measured"}{"score"};
 $ft->{"after"}=$final;
 $ft->{"changed"}=json_bool($best->{"round"});
 $ft->{"kept_round"}=$best->{"round"};
 $ft->{"stage"}="done";
 $state->{"export"}=$best->{"export"};
 my $numbers=sprintf("Average colour error went from %.2f to %.2f dE2000.",$first->{"mean"},$final->{"mean"});
 my $summary;
 if($best->{"round"}) {
  fine_tune_note_export($best->{"export"},$config,$first,$final);
  $ft->{"result_id"}="3d:$1" if(($best->{"export"}{"payload_path"}||"") =~ m{([^/]+)\.bin$});
  $summary="$numbers The new LUT is on the TV and saved in Calibration History. The $original is still there too.";
  # The readings leave an OLED warm, which is easy to mistake for a greyscale error.
  $summary.=" Give the panel about 3 minutes to settle before you measure dark greys."
   if($standalone && $hdr && ($config->{"display_type"}||"") =~ /oled/i);
 } elsif($stopped || $failure ne "") {
  $summary=sprintf("The $original is on the TV (%.2f dE2000 on average).",$first->{"mean"});
 } elsif($first->{"mean"} <= $good_enough) {
  $summary=sprintf("This LUT already measures %.2f dE2000 on average, so nothing was changed.",$first->{"mean"});
 } else {
  $summary=sprintf("No correction measured better than the $original (%.2f dE2000 on average), so the $original is on the TV.",$first->{"mean"});
 }
 $summary="Fine tune stopped early. $summary" if($stopped);
 $summary="Fine tune stopped early: $failure. $summary" if($failure ne "");
 $summary=~s/\.\. /. /;
 $ft->{"stopped"}=json_bool($stopped || $failure ne "");
 $ft->{"summary"}=$summary;
 log_line("fine tune: $summary");
 write_state($state);
}

# Fine tune as the last step of a 3D LUT Auto Cal: the LUT that was just built
# is measured on the TV and corrected from those readings.
sub fine_tune_after_wanted {
 my ($config,$state)=@_;
 return 0 if(!$config->{"fine_tune_after"} || $config->{"fixture_mode"} || $config->{"solve_only"});
 return 0 if(lc($config->{"signal_mode"}||"") !~ /\A(?:sdr|hdr10)\z/ || lc($config->{"method"}||"") eq "imported");
 return ($state->{"upload_verified"} && $state->{"terminal_commit_verified"}) ? 1 : 0;
}

# The calibration is finished and on the TV here, so a problem while measuring
# is reported and leaves it as it is. Only a stop, or a TV left without a
# known LUT, ends the run.
sub run_fine_tune_after {
 my ($config,$state,$export,$model,$cube_u16,$payload_u16,$cube_size,$payload_size)=@_;
 log_line("3D LUT Auto Cal: fine tuning the new LUT from colours measured through it");
 $config->{"fine_tune_white"}=[autocal3d_target_white_xy()];
 $config->{"fine_tune_neutral_guard"}=$model->{"neutral_neighborhood_identity_enabled"} ? 1 : 0;
 $config->{"fine_tune_source"}=($export->{"payload_path"}||"") =~ m{([^/]+)\.bin$} ? "3d:$1" : "";
 my $ok=eval { run_fine_tune($config,$state,$export,$cube_u16,$payload_u16,$cube_size,$payload_size); 1 };
 my $error=$ok ? "" : ($@||"unknown error");
 $error=~s/\s+$//;
 my $ft=ref($state->{"fine_tune"}) eq "HASH" ? $state->{"fine_tune"} : ($state->{"fine_tune"}={});
 # A stop is held back until the best LUT is on the TV again.
 my $stopped=$LG_3D_HOLD_CANCEL || $error =~ /^cancelled$/i;
 $LG_3D_HOLD_CANCEL=0;
 if($error ne "" && ($ft->{"restoring"} || lg_calibration_end_retry_forbidden($state))) {
  $state->{"upload_verified"}=json_false();
  $state->{"terminal_commit_verified"}=json_false();
  die "The TV did not take the 3D LUT back after the fine tune: $error\n";
 }
 die "cancelled\n" if($stopped);
 return if($error eq "");
 $ft->{"stage"}="done";
 $ft->{"changed"}=json_false();
 $ft->{"summary"}="The fine tune did not run, so the first LUT is on the TV: $error";
 log_line("fine tune: ".$ft->{"summary"});
 write_state($state);
}

# Remove the files of a correction that was not kept.
sub fine_tune_discard {
 my ($entry)=@_;
 return if(ref($entry) ne "HASH" || !$entry->{"round"} || ref($entry->{"export"}) ne "HASH");
 foreach my $key (qw(cube_path payload_path metadata_path)) {
  my $path=$entry->{"export"}{$key}||"";
  unlink($path) if($path =~ m{_finetune_[^/]*\.(?:cube|bin|json)$} && -f $path);
 }
}

# Record where a tuned LUT came from and what it gained.
sub fine_tune_note_export {
 my ($export,$config,$before,$after)=@_;
 my $path=$export->{"metadata_path"}||"";
 my $meta=decode_json_safe(read_file($path),{});
 return if(ref($meta) ne "HASH" || !keys(%{$meta}));
 $meta->{"fine_tuned_from"}=$config->{"fine_tune_source"}||"";
 $meta->{"fine_tune_thorough"}=json_true() if($config->{"fine_tune_thorough"});
 $meta->{"fine_tune_before"}=sprintf("%.3f",$before->{"mean"})+0;
 $meta->{"fine_tune_after"}=sprintf("%.3f",$after->{"mean"})+0;
 write_file($path,$json->encode($meta),0);
}

sub upload_requested {
 my ($config)=@_;
 return ($config->{"upload"} || ($config->{"output"}||"") eq "upload") ? 1 : 0;
}

# Classify the best measured shadow pass without turning any improvement into
# convergence. A useful best-effort correction remains a valid terminal result,
# but it must stay distinguishable from a pass that actually met tolerance.
# One sentence for the end of a standalone shadow fix: what the shadow band
# and the mid-tone trim each ended on. Worst values are fractions of target.
sub hdr20_postcal_standalone_summary {
 my ($shadow)=@_;
 $shadow={} if(ref($shadow) ne "HASH");
 my $status=$shadow->{"status"}||"";
 my %text=(
  self_gated => "Shadows were already on target; nothing was changed",
  converged => "Shadows are on target",
  best_effort => "Shadows improved but did not reach tolerance",
  reverted => "The shadow passes measured no better, so the tone curve was left as it was",
 );
 my $out=$text{$status} || "Shadow fix finished (".($status||"unknown").")";
 if(defined($shadow->{"best_worst"}) && ($status eq "converged" || $status eq "best_effort")) {
  $out.=sprintf(" (worst grey %.1f%% from target)",100*abs($shadow->{"best_worst"}+0));
 }
 my $trim=ref($shadow->{"trim"}) eq "HASH" ? $shadow->{"trim"} : {};
 if(($shadow->{"method"}||"") eq "tone" && ($trim->{"method"}||"") eq "tone") {
  my @before=map { abs($_-1) } values %{$trim->{"lifts_before"}||{}};
  my @after=map { abs($_-1) } values %{$trim->{"lifts_after"}||{}};
  return "The greys were already on target, so nothing was changed." if($status eq "self_gated");
  return "No grey measured better, so the tone curve was left as it was." if($status eq "reverted" || !@before || !@after);
  my $mean=sub { my $sum=0; $sum+=$_ foreach(@_); return 100*$sum/@_; };
  return sprintf("Average brightness error of the 5 to %d%% greys went from %.1f%% to %.1f%%, the highest from %.1f%% to %.1f%%.",
   (sort { $b <=> $a } keys %{$trim->{"lifts_after"}})[0],$mean->(@before),$mean->(@after),
   100*($trim->{"worst_before"}||0),100*($trim->{"worst_after"}||0));
 }
 my $trim_status=$trim->{"status"}||"";
 if($trim_status eq "converged" || $trim_status eq "best_effort") {
  $out.=sprintf(". Mid-tones trimmed from %.1f%% to %.1f%% off target",100*abs(($trim->{"worst_before"}||0)+0),100*abs(($trim->{"worst_after"}||0)+0));
 } elsif($trim_status eq "within_tolerance") {
  $out.=". Mid-tones were already inside 1%";
 } elsif($trim_status eq "reverted") {
  $out.=". The mid-tone trim measured no better and was dropped";
 }
 return $out.".";
}

sub hdr20_postcal_best_status {
 my ($improved,$best_worst,$baseline_worst,$tol)=@_;
 return "reverted" if(!$improved);
 return "reverted" if(!defined($best_worst) || !defined($baseline_worst) || $best_worst+0 >= $baseline_worst+0);
 return "converged" if(defined($tol) && $best_worst+0 <= $tol+0);
 return "best_effort";
}

# A measured/exported LUT is not a successful AutoCal when the operator asked
# for it to be committed to the TV.  Keep this check side-effect free so
# both the worker and regression tests can exercise every terminal contract.
sub autocal3d_full_workflow_requires_hdr_tone_map {
 my ($config)=@_;
 return 0 unless(ref($config) eq "HASH" && $config->{"full_workflow"});
 return lc($config->{"signal_mode"}||"") eq "hdr10" ? 1 : 0;
}

sub autocal3d_commit_error {
 my ($config,$state)=@_;
 return "" if(ref($config) ne "HASH" || ref($state) ne "HASH");
 return "" if(!upload_requested($config) || $config->{"fixture_mode"});
 if(!$state->{"upload_verified"}) {
  my $detail=$state->{"upload_message"}
   || ((ref($state->{"upload_probe"}) eq "HASH") ? ($state->{"upload_probe"}{"message"}||"") : "")
   || "the TV did not verify the uploaded payload";
  my $attempts=$state->{"upload_attempt_count"}||0;
  my $attempt_text=$attempts ? " after $attempts attempt".($attempts==1?"":"s") : "";
  return "3D LUT upload was not verified$attempt_text: $detail";
 }
 my $full_hdr=autocal3d_full_workflow_requires_hdr_tone_map($config);
 if($full_hdr && (($state->{"tone_map_upload_status"}||"") ne "ok" || (!$state->{"tone_map_uploaded"} && !$state->{"tone_map_skipped"}))) {
  return "HDR tone-map finalisation failed because no measured peak luminance reached the 3D worker. The calibration session remains held; restart the TV before another calibration."
   if(($state->{"tone_map_upload_error_code"}||"") eq "lg-tone-map-peak-missing");
  my $detail=$state->{"tone_map_upload_message"}||"the HDR tone-map commit was not confirmed";
  return "HDR tone-map upload failed after the 3D LUT was verified: $detail";
 }
 if($full_hdr && $config->{"lg_autocal_hdr20_postcal_shadow_enable"}) {
  my $shadow=ref($state->{"hdr20_postcal_shadow"}) eq "HASH" ? $state->{"hdr20_postcal_shadow"} : {};
  my $shadow_status=$shadow->{"status"}||"";
  return "HDR shadow correction did not reach a valid terminal state: ".($shadow->{"note"}||$shadow_status||"not completed")
   if($shadow_status !~ /^(?:self_gated|converged|best_effort|reverted)$/);
  return "HDR shadow correction did not re-establish the calibrated TV session: ".($shadow->{"note"}||"the reset/DPG staging acknowledgement was missing")
   if(!$shadow->{"reestablished"});
  my $lut_status=$state->{"postcal_shadow_recommit_lut_status"}||"";
  my $tone_status=$state->{"postcal_shadow_recommit_tonemap_status"}||"";
  my $lut_response=ref($state->{"postcal_shadow_recommit_lut_detail"}) eq "HASH"
   ? $state->{"postcal_shadow_recommit_lut_detail"} : {};
  my $lut_verified=$lut_response->{"upload_verified"} ? 1 : 0;
  if($lut_status ne "ok" || !$lut_verified || $tone_status ne "ok") {
   my $lut_detail=$lut_response->{"message"}||$lut_status||"not attempted";
   $lut_detail.=" (readback not verified)" if($lut_status eq "ok" && !$lut_verified);
   my $tone_detail=ref($state->{"postcal_shadow_recommit_tonemap_detail"}) eq "HASH"
    ? ($state->{"postcal_shadow_recommit_tonemap_detail"}{"message"}||$tone_status||"not attempted") : ($tone_status||"not attempted");
   return "HDR shadow finalisation did not verify both commits (3D LUT: $lut_detail; tone map: $tone_detail)";
  }
 }
 return "";
}

sub lg_generation_legacy_neutral_guard_enabled {
 my ($generation)=@_;
 return 0 if(ref($generation) ne "HASH");
 return 1 if($generation->{"ddc_only_white_balance"});
 return 1 if($generation->{"picture_mode_read_forbidden"});
 my $year=defined($generation->{"platform_year"}) ? ($generation->{"platform_year"}+0) : 0;
 return 1 if($year && $year <= 2021);
 my $webos_major=defined($generation->{"webos_major"}) ? ($generation->{"webos_major"}+0) : 0;
 return 1 if($webos_major && $webos_major <= 6);
 my $series=uc($generation->{"series"}||"");
 return 1 if($series =~ /^[BCGZ]1$/);
 return 0;
}

sub neutral_neighborhood_identity_enabled {
 my ($config)=@_;
 return 0 if(ref($config) ne "HASH");
 return 1 if($config->{"neutral_neighborhood_identity_enabled"});
 my $generation=(ref($config->{"lg_generation"}) eq "HASH") ? $config->{"lg_generation"} : $config->{"preflight_lg_generation"};
 return lg_generation_legacy_neutral_guard_enabled($generation);
}

# Whether exact-neutral cube nodes stay identity (1D greyscale owns them).
# Policies:
#  * include_greyscale=1 / neutral_axis_identity=0  → solve greys into the cube
#    (Resolve / madVR / host apps; default for solve_only export).
#  * include_greyscale=0 / neutral_axis_identity=1 → force identity greys
#    (LG AutoCal dual-LUT; default for live LG profile+upload).
# Explicit keys win; else solve_only includes greys, everything else keeps
# identity for DPG compatibility.
sub neutral_axis_identity_enabled {
 my ($config)=@_;
 return 1 if(ref($config) ne "HASH");
 if(defined($config->{"include_greyscale"})) {
  return ($config->{"include_greyscale"}+0) ? 0 : 1;
 }
 if(defined($config->{"neutral_axis_identity"})) {
  return ($config->{"neutral_axis_identity"}+0) ? 1 : 0;
 }
 # Export / offline solve: complete cube for host software.
 return 0 if($config->{"solve_only"});
 # LG AutoCal (standalone or full workflow): 1D DPG owns greys.
 return 1;
}

sub neutral_axis_source_label {
 my ($config,$adjacent)=@_;
 if(!neutral_axis_identity_enabled($config)) {
  return "greyscale included in 3D cube (export / complete-LUT mode)";
 }
 return $adjacent
  ? "exact diagonal identity plus grey-balanced neighbours after current 1D greyscale path"
  : "exact diagonal identity after current 1D greyscale path";
}

sub wrgb_chroma_luma_comp_enabled {
 my ($config,$cw,$wy,$method)=@_;
 return 0 if(!($wy > 0 && $cw > 0 && $cw < $wy*0.98));
 if(ref($config) eq "HASH" && defined($config->{"lg_autocal_3dlut_chroma_luma_comp"})) {
  return ($config->{"lg_autocal_3dlut_chroma_luma_comp"}+0) ? 1 : 0;
 }
 $method=lc($method||"");
 # Prefer config method when volume paths call model_from_readings("matrix")
 # only to harvest corner contrib.
 if(ref($config) eq "HASH" && defined($config->{"method"}) && $config->{"method"} ne "") {
  $method=lc($config->{"method"});
 }
 # Matrix: default OFF (HDR Full AutoCal matrix regressed with default ON).
 # Hybrid/skeleton: default ON when WRGB gap is present (mid-sat overshoot).
 return 1 if($method eq "hybrid" || $method eq "skeleton");
 return 0;
}

# At SDR light levels a WRGB panel's R+G+B sum is within a few percent of its
# white, so almost every colour can reach the luminance the white asks for.
# Lowering the colour targets to R+G+B, plus the mid-saturation dimming meant
# for HDR peaks where white is far above R+G+B, only made SDR colours too dim.
# The multi-level profile (hybrid/skeleton) measures the panel's real mixing,
# so the solve aims at the true target there. Other panel types are unchanged.
sub sdr_colour_reaches_white {
 my ($signal_mode,$method,$is_wrgb,$cw,$wy)=@_;
 return 0 if(!$is_wrgb);
 return 0 if(lc($signal_mode||"") ne "sdr");
 return 0 if($method ne "hybrid" && $method ne "skeleton");
 return 0 if(!($wy > 0 && $cw > 0));
 return ($cw >= $wy*0.90 && $cw <= $wy*1.10) ? 1 : 0;
}

sub wrgb_mid_sat_matrix_blend_enabled {
 my ($config,$method,$colour_uses_white)=@_;
 $method=lc($method||"");
 return 0 if(!($method eq "hybrid" || $method eq "skeleton"));
 if(ref($config) eq "HASH" && defined($config->{"lg_autocal_3dlut_mid_sat_blend"})) {
  return ($config->{"lg_autocal_3dlut_mid_sat_blend"}+0) ? 1 : 0;
 }
 return 0 if($colour_uses_white);
 return 1; # default ON for hybrid/skeleton
}

sub reset_3d_lut_to_unity_before_profile {
 my ($config,$state)=@_;
 return undef if(!upload_requested($config) || $config->{"fixture_mode"});
 # Full autocal: the greyscale stage already opened CAL_START and uploaded
 # an identity BT2020 gamut + identity 3D LUT container (Step 1 of the
 # Reference-matching flow), and the commit path leaves CAL_START active
 # (Step 2) so this 3D LUT worker inherits it. We MUST NOT open a new
 # CAL_START/CAL_END here -- that would close the greyscale's session
 # and break the post-DPG gamut + 3D LUT rebind the tone map depends on.
 if($config->{"full_workflow"}) {
  my $source=($config->{"skip_preprofile_unity_reset"} && $config->{"preflight_3d_lut_verified"})
   ? "full_autocal_preflight"
   : "full_autocal_greyscale_stage";
  my $reset={
   status => "ok",
   skipped => json_true(),
   upload_verified => json_true(),
   source => $source,
   completed_at => $config->{"preflight_3d_lut_completed_at"}||undef,
   upload_command => $config->{"preflight_3d_lut_upload_command"}||$config->{"upload_command"}||"",
   get_command => $config->{"preflight_3d_lut_get_command"}||$config->{"get_command"}||"",
   lg_generation => (ref($config->{"preflight_lg_generation"}) eq "HASH") ? $config->{"preflight_lg_generation"} : undef,
  };
  $config->{"lg_generation"}=$reset->{"lg_generation"} if(ref($reset->{"lg_generation"}) eq "HASH");
  $state->{"unity_reset"}=$reset;
  $state->{"unity_reset_verified"}=json_true();
  $state->{"upload_supported"}=json_true();
  write_state($state);
  return $reset;
 }
 die "cancelled\n" if(cancelled());
 $state->{"phase"}="unity_reset";
 $state->{"current_step"}=0;
 $state->{"current_name"}="Resetting LG 3D LUT";
 $state->{"message"}="Writing verified unity 3D LUT before profile reads";
 write_state($state);
 my $reset=api_json("POST","/api/lg/3d-lut/reset",{
  picture_mode => $config->{"picture_mode"}||"",
  signal_mode => $config->{"signal_mode"}||"",
  upload_command => $config->{"upload_command"}||"",
  get_command => $config->{"get_command"}||"",
  helper_timeout => 220,
 },245);
 if(ref($reset) eq "HASH" && ref($reset->{"lg_generation"}) eq "HASH") {
  $config->{"lg_generation"}=$reset->{"lg_generation"};
 }
 $state->{"unity_reset"}=$reset;
 $state->{"unity_reset_verified"}=(ref($reset) eq "HASH" && $reset->{"status"} eq "ok" && $reset->{"upload_verified"}) ? json_true() : json_false();
 $state->{"upload_supported"}=(ref($reset) eq "HASH" && $reset->{"status"} eq "ok") ? json_true() : json_false();
 write_state($state);
 if(ref($reset) ne "HASH" || $reset->{"status"} ne "ok" || !$reset->{"upload_verified"}) {
  my $message=(ref($reset) eq "HASH" && $reset->{"message"}) ? $reset->{"message"} : "LG 3D LUT reset did not verify.";
  die "Unable to reset LG 3D LUT to unity before profiling - $message\n";
 }
 return $reset;
}

# --- HDR20 post-cal shadow correction (PQ EOTF + ICtCp delta-E) ---
# PGMath owns the shared ST 2084, ICtCp and delta-E implementations used by
# both AutoCal workers. The code below owns only the 3D correction policy.

# Taper for the HDR20 post-cal shadow correction. 0 at index 0 (true
# black pinned); linear 0->1 for 0 < i < 14 (ramp up from black;
# protects sub-1.4% IRE); 1.0 for 14 <= i <= band_top; linear 1->0 for
# band_top < i <= taper_top (tapering back to 0); 0 beyond taper_top.
# band_top / taper_top are 1024-point DPG-domain indices mapping to
# the spec's band_top_ire / taper_top_ire knobs (defaults 25 / 30 IRE
# -> indices 257 / 308). The band START is fixed at idx 14 (1.4% IRE)
# -- that anchor is a hard constraint of the HDR20 26-pt ladder and
# must not move with the band/taper knobs.
sub hdr20_postcal_taper {
 my ($i,$band_top,$taper_top)=@_;
 $band_top=257 if(!defined($band_top) || $band_top+0 <= 0);
 $band_top=$band_top+0;
 $taper_top=308 if(!defined($taper_top) || $taper_top+0 <= 0);
 $taper_top=$taper_top+0;
 $i=int($i+0) if(defined($i));
 return 0 if(!defined($i) || $i <= 0);
 return 0 if($i > $taper_top);
 my $band_start=14;
 if($i < $band_start) { return ($i+0)/$band_start; }
 if($i <= $band_top) { return 1.0; }
 my $denom=$taper_top-$band_top;
 return ($denom <= 0) ? 0 : (1.0 - (($i-$band_top)+0)/$denom);
}

# Build the corrected 3x1024 DPG array from the committed base + magnitude
# M (in DPG counts, luminance-neutral: same subtraction on R, G, B).
# DPG_base is the array the 3D worker received from the WebUI in
# full_workflow_dpg_data (or hdr20_1d_dpg_data). The output keeps the
# base's index 0 = 0 (true black pinned) and stays ascending by the
# caller's choice of monotone-clamp afterwards.
sub hdr20_postcal_apply_correction {
 # DPG_base is the planar 3072-element array committed by the worker:
 # R = [0..1023], G = [1024..2047], B = [2048..3071]. This matches the
 # identity build in usr/sbin/pgenerator-lg (channel-major push) and the
 # readback checks that key off my $base = $channel*1024.
 # Apply the same magnitude `sub` to R/G/B (luminance-neutral) and
 # return a NEW 3072-element planar array; do not mutate the input.
 # The loop walks channel-major so the output ordering matches the
 # spec: out[0..1023] = R block, out[1024..2047] = G block,
 # out[2048..3071] = B block. The taper is per-index `k` (a single
 # channel-independent shadow band), so we compute `sub` once per k and
 # apply it to all three channels.
 my ($dpg_base,$M,$band_top,$taper_top)=@_;
 return undef if(ref($dpg_base) ne "ARRAY" || scalar(@{$dpg_base}) != 3072);
 $M=0 if(!defined($M));
 $M=$M+0;
 my @out=(0) x 3072;
 for(my $channel=0;$channel<3;$channel++) {
  my $base=$channel*1024;
  for(my $k=0;$k<1024;$k++) {
   my $t=($k == 0) ? 0 : hdr20_postcal_taper($k,$band_top,$taper_top);
   my $sub=int($M*$t+0.5);
   my $v=$dpg_base->[$base+$k]-$sub;
   $v=0 if($v < 0);
   $out[$base+$k]=$v;
  }
 }
 # Pin true black at index 0 of EACH channel block.
 $out[0]=0;
 $out[1024]=0;
 $out[2048]=0;
 return \@out;
}

# Monotone-clamp each channel block of a planar 3072-element DPG
# array ascending, floor at 0, and pin block index 0 = 0 (true black).
# Block layout: R = [0..1023], G = [1024..2047], B = [2048..3071].
# Each channel's ascending walk resets at its own block boundary -- the
# "previous" value MUST NOT cross channel boundaries (B[0] must not be
# forced >= R[1023]). Returns a NEW array; does not mutate the input.
sub hdr20_postcal_monotone_clamp {
 my ($dpg)=@_;
 return undef if(ref($dpg) ne "ARRAY" || scalar(@{$dpg}) != 3072);
 my @out=(0) x 3072;
 for(my $channel=0;$channel<3;$channel++) {
  my $base=$channel*1024;
  my $prev=0;
  for(my $k=0;$k<1024;$k++) {
   my $v=$dpg->[$base+$k]+0;
   $v=0 if($k == 0);
   $v=0 if($v < 0);
   if($k > 0 && $v < $prev) { $v=$prev; }
   $out[$base+$k]=$v;
   $prev=$v;
  }
 }
 return \@out;
}

# Build the corrected 3x1024 DPG array from the committed base + a list
# of per-anchor counts. Replaces the single-M flat-taper
# (hdr20_postcal_apply_correction) approach with a PER-ANCHOR piecewise
# correction: each anchor's measured lift drives its OWN magnitude of
# roll-down, so mids don't get over-corrected when only the 5% anchor
# was lifted. Luminance-neutral: same sub on R, G, B (PQ-lifted panels
# typically lift all three channels uniformly).
#
# Shape (per DPG index k):
#   k = 0            -> 0  (true black pinned)
#   0 < k < 14       -> ramp from 0 up to c0 over k=0..14
#                      (smooth rise from black to the 1.4%-onward plateau)
#   14 <= k <= 51    -> c0 (1.4%..5% plateau at the first/5% anchor count)
#   51 < k <= 103    -> linear interp c0..c1 (between first and second anchors)
#   ...between any two anchors a..b, linear interp ca..cb...
#   lastIdx < k <= lastIdx+51 -> ramp cl down to 0
#                                 (257 < k <= 308: smooth fall from the last
#                                  anchor's count back to zero)
#   k > lastIdx+51   -> 0  (no correction above ~30% IRE)
#
# $anchors is an arrayref of [dpg_index, counts] pairs, sorted ascending
# by index, counts >= 0. The DPG base and output are planar
# channel-major: R = [0..1023], G = [1024..2047], B = [2048..3071].
# After this returns, the caller MUST run hdr20_postcal_monotone_clamp
# to enforce ascending-by-channel and pin true black.
sub hdr20_postcal_apply_profile {
 my ($dpg_base,$anchors)=@_;
 return undef if(ref($dpg_base) ne "ARRAY" || scalar(@{$dpg_base}) != 3072);
 return undef if(ref($anchors) ne "ARRAY" || scalar(@{$anchors}) == 0);
 # Normalize: drop malformed entries (not arrayref, bad index/counts),
 # floor counts at 0 (pull-DOWN only -- a sub-zero count would lift the
 # band, which the design rejects). Sort ascending by dpg index.
 my @sorted;
 for my $entry (@{$anchors}) {
  next if(ref($entry) ne "ARRAY" || scalar(@{$entry}) < 2);
  my $idx=$entry->[0];
  next if(!defined($idx) || $idx+0 < 0);
  my $cnt=$entry->[1];
  next if(!defined($cnt));
  $cnt=$cnt+0;
  $cnt=0 if($cnt < 0);
  push @sorted, [$idx+0,$cnt];
 }
 @sorted=sort { $a->[0] <=> $b->[0] } @sorted;
 return undef if(scalar(@sorted) == 0);
 my $first_idx=$sorted[0]->[0];
 my $last_idx=$sorted[-1]->[0];
 my $first_count=$sorted[0]->[1];
 my $last_count=$sorted[-1]->[1];
 # Ramp-out end-index (lastIdx + 51): beyond this is untouched.
 my $ramp_end=$last_idx+51;
 # Edge cases: first_idx==0 -> no leading ramp. first_idx==14 -> ramp
 # from 0 to first_count over k=1..14. first_idx<14 is also handled
 # (the ramp formula clamps at 0 below first_idx).
 my $leading_ramp_end=14;
 $leading_ramp_end=$first_idx if($first_idx < $leading_ramp_end);
 # Per-index correction: walk k=0..1023, compute counts_at(k), subtract
 # from each channel's block at index k.
 my @out=(0) x 3072;
 for(my $k=0;$k<1024;$k++) {
  my $ck=0;
  if($k <= 0) {
   $ck=0;
  } elsif($k > $ramp_end) {
   $ck=0;
  } elsif($k < $leading_ramp_end) {
   # Ramp from 0 at k=0 (k=1 below) up to first_count at k=leading_ramp_end.
   # ck = first_count * k / leading_ramp_end. With leading_ramp_end=14
   # this gives 0 at k=0 and first_count at k=14.
   $ck=$first_count * ($k+0) / ($leading_ramp_end+0);
  } elsif($k <= $first_idx) {
   # Plateau at first_count from leading_ramp_end up to first_idx.
   $ck=$first_count;
  } elsif($k > $last_idx) {
   # Ramp from last_count at k=last_idx+1 down to 0 at k=ramp_end.
   # Note: k > $last_idx but k <= $ramp_end so we are on the tail.
   $ck=$last_count * (($ramp_end - $k)+0) / ($ramp_end - $last_idx);
  } else {
   # Between two anchors a..b: linear interpolate ca..cb.
   # Find the anchor pair that brackets k.
   my $ca=$first_count;
   my $cb=$first_count;
   my $ia=$first_idx;
   my $ib=$first_idx;
   for(my $j=0;$j<scalar(@sorted)-1;$j++) {
    my $a=$sorted[$j]->[0];
    my $b=$sorted[$j+1]->[0];
    if($k >= $a && $k <= $b) {
     $ia=$a; $ib=$b;
     $ca=$sorted[$j]->[1];
     $cb=$sorted[$j+1]->[1];
     last;
    }
   }
   if($ib == $ia) {
    $ck=$ca;
   } else {
    $ck=$ca + ($cb - $ca) * (($k - $ia)+0) / ($ib - $ia);
   }
  }
  # Floor counts at 0 (pull-down only). The piecewise shape is non-
  # negative everywhere, but clamp defensively.
  $ck=0 if($ck < 0);
  # RATIO-PRESERVING subtraction: the greyscale cal leaves the three
  # channel curves deliberately unequal in the shadow band (grey
  # balance -- e.g. B ~13% under G on the C1), so subtracting the SAME
  # count from R/G/B cuts the smallest channel proportionally hardest
  # and skews post-cal chroma (measured: equal-count trim moved B:G at
  # idx 26 from 0.867 to 0.848 => 5% grey went yellow while cal-time
  # chroma read clean). Scale each channel's subtraction by its share
  # of the local channel mean instead: same total roll-down, R:G:B
  # ratio (and therefore the calibrated grey balance) preserved.
  my $mean=($dpg_base->[$k]+$dpg_base->[1024+$k]+$dpg_base->[2048+$k])/3;
  for(my $channel=0;$channel<3;$channel++) {
   my $base=$channel*1024;
   my $bv=$dpg_base->[$base+$k];
   my $sub=($mean > 0) ? int($ck*$bv/$mean+0.5) : int($ck+0.5);
   my $v=$bv-$sub;
   $v=0 if($v < 0);
   $out[$base+$k]=$v;
  }
 }
 # Pin true black at index 0 of EACH channel block (must stay 0 even
 # if dpg_base is somehow non-zero there -- shouldn't be, but defensive).
 $out[0]=0;
 $out[1024]=0;
 $out[2048]=0;
 return \@out;
}

# Prefix shelf for the dynamic zone probe: subtract `depth` counts
# (ratio-preserving per channel, like apply_profile) from every index in
# 14..x_end, with the standard 0->depth ramp over 1..14 protecting true
# black. The shelf ENDS with an up-jump at x_end+1, which is monotone-
# compatible (ascending is preserved), unlike a mid-curve notch whose
# leading edge the monotone clamp would flatten. Caller must still run
# hdr20_postcal_monotone_clamp on the result.
sub hdr20_postcal_prefix_shelf {
 my ($dpg_base,$x_end,$depth)=@_;
 return undef if(ref($dpg_base) ne "ARRAY" || scalar(@{$dpg_base}) != 3072);
 $x_end=int($x_end+0);
 $depth=$depth+0;
 return undef if($x_end < 14 || $depth <= 0);
 my @out=@{$dpg_base};
 for(my $k=1;$k<=$x_end && $k<1024;$k++) {
  my $ck=($k < 14) ? $depth*$k/14 : $depth;
  my $mean=($dpg_base->[$k]+$dpg_base->[1024+$k]+$dpg_base->[2048+$k])/3;
  for(my $channel=0;$channel<3;$channel++) {
   my $base=$channel*1024;
   my $bv=$dpg_base->[$base+$k];
   my $sub=($mean > 0) ? int($ck*$bv/$mean+0.5) : int($ck+0.5);
   my $v=$bv-$sub;
   $v=0 if($v < 0);
   $out[$base+$k]=$v;
  }
 }
 $out[0]=0; $out[1024]=0; $out[2048]=0;
 return \@out;
}

# Matrix key for one TV: generation series plus model name (a seed
# measured on another panel of the same series must not fire here).
# Empty when either is missing.
sub hdr20_postcal_matrix_key {
 my ($lg_generation)=@_;
 return "" if(ref($lg_generation) ne "HASH");
 my $series=lc($lg_generation->{"series"}||"");
 $series=~s/[^a-z0-9]+//g;
 my $model=lc($lg_generation->{"model_name"}||"");
 $model=~s/[^a-z0-9]+//g;
 return "" if($series eq "" || $model eq "");
 return $series.$model;
}

# Load the per-TV seed matrix from disk. Returns the seed magnitude in
# DPG counts (>= 0). Looks up the generation series plus model name;
# legacy signal-mode entries are not TV-specific and are ignored.
# Falls back to the configured
# _seed_counts when no entry matches. No-op when the file is
# missing/unreadable -- the caller treats "no seed" as 0, which still
# allows the loop to converge from the live read alone.
sub hdr20_postcal_load_matrix {
 my ($path,$lg_generation,$signal_mode,$seed_counts)=@_;
 $path="" if(!defined($path));
 $path="/etc/PGenerator/hdr20_postcal_shadow_matrix.json" if($path eq "");
 $seed_counts=0 if(!defined($seed_counts) || $seed_counts+0 < 0);
 $seed_counts=$seed_counts+0;
 return $seed_counts if($path eq "" || !-f $path);
 my $raw=read_file($path);
 return $seed_counts if($raw eq "");
 my $data=decode_json_safe($raw,undef);
 return $seed_counts if(!defined($data) || ref($data) ne "HASH");
 my $hdr=$data->{"hdr20"};
 return $seed_counts if(ref($hdr) ne "HASH");
 my $tv_key=hdr20_postcal_matrix_key($lg_generation);
 # Lookup order: the series+model key, then the explicit _seed_counts
 # fallback. A legacy entry under the signal-mode key (written by a run
 # whose generation record lacked series or model) is never applied: it
 # would shadow the configured knob for every later run sharing the file.
 # Unknown TV falls through to seed_counts so the loop still converges
 # from the live read.
 foreach my $key ($tv_key) {
  next if($key eq "");
  if(ref($hdr->{$key}) eq "HASH" && defined($hdr->{$key}->{"seed_counts"})) {
   my $entry_seed=$hdr->{$key}->{"seed_counts"}+0;
   # List context also returns the matching entry and the key it was
   # found under, so the caller can check the entry's picture mode and
   # TV identity before using it.
   return (wantarray ? ($entry_seed,$hdr->{$key},$key) : $entry_seed) if($entry_seed >= 0);
  }
 }
 return wantarray ? ($seed_counts,undef,"") : $seed_counts;
}

# Persist the converged M back into the matrix for this TV. Loads the
# existing file (or starts fresh), updates the matching series/model
# entry, writes atomically. Missing directories are created. The write
# is best-effort: a failure is logged but never fatal -- the seed is a
# performance optimization, not a correctness requirement.
sub hdr20_postcal_save_matrix {
 my ($path,$lg_generation,$signal_mode,$m_counts,$band_top,$taper_top,$picture_mode)=@_;
 $path="/etc/PGenerator/hdr20_postcal_shadow_matrix.json" if(!defined($path) || $path eq "");
 $m_counts=0 if(!defined($m_counts));
 $m_counts=$m_counts+0;
 $band_top=25 if(!defined($band_top) || $band_top+0 <= 0);
 $band_top=$band_top+0;
 $taper_top=30 if(!defined($taper_top) || $taper_top+0 <= 0);
 $taper_top=$taper_top+0;
 # Series plus model name; the signal-mode key is the legacy fallback
 # for a run with no generation (never applied on load).
 my $key=hdr20_postcal_matrix_key($lg_generation);
 if($key eq "" && defined($signal_mode)) {
  $key=lc($signal_mode);
  $key=~s/[^a-z0-9]+//g;
 }
 return 0 if($key eq "");
 my $raw=(-f $path) ? read_file($path) : "";
 my $data={};
 if($raw ne "") { $data=decode_json_safe($raw,{}); }
 $data={} if(ref($data) ne "HASH");
 my $hdr=$data->{"hdr20"};
 $hdr={} if(ref($hdr) ne "HASH");
 my $entry=$hdr->{$key};
 $entry={} if(ref($entry) ne "HASH");
 $entry->{"seed_counts"}=int($m_counts+0.5);
 $entry->{"band_top_ire"}=$band_top;
 $entry->{"taper_top_ire"}=$taper_top;
 $entry->{"tol"}=0.15;
 # The seed only makes sense for the picture mode it was measured in.
 $entry->{"picture_mode"}=$picture_mode if(defined($picture_mode) && $picture_mode ne "");
 $hdr->{$key}=$entry;
 $data->{"hdr20"}=$hdr;
 my $encoded=$json->encode($data);
 return 0 if(!write_file($path,$encoded,0));
 chmod(0666,$path) if(-f $path);
 return 1;
}

# PQ target luminance for the 5% grey probe step. Limited-range PQ at
# code 108 (the 5% HDR20 10-bit limited anchor the WebUI sends), clipped
# to the measured 100% white peak (PQ can't ask the panel for more than
# its calibrated peak). peak_luminance <= 0 falls back to 10000 nits
# (un-clipped target).
sub hdr20_postcal_target5_for_step {
 my ($step,$peak_luminance)=@_;
 my $r=defined($step->{"r"}) ? ($step->{"r"}+0) : 108;
 my $g=defined($step->{"g"}) ? ($step->{"g"}+0) : $r;
 my $b=defined($step->{"b"}) ? ($step->{"b"}+0) : $r;
 # Step codes differ across runs (8-bit Ltd=27, 10-bit Ltd=108, 10-bit
 # Full=51, etc.). The spec gives a single anchor (code 108, 10-bit Ltd)
 # but the WebUI sends THIS run's actual 5% code via postcal_shadow_probe_step,
 # so we derive the normalized limited-range fraction from whichever code
 # we got. Limited = (code - black_code)/span, Full = code/max. The probe
 # step carries input_max and pattern_signal_range so we can be precise.
 my $input_max=(defined($step->{"input_max"}) && $step->{"input_max"}+0 > 0) ? ($step->{"input_max"}+0) : 1023;
 my $signal_range=(defined($step->{"pattern_signal_range"}) && $step->{"pattern_signal_range"} eq "2") ? "full" : "limited";
 # Limited black and span scale with the step's code depth: 16/219 for
 # 8-bit (input_max 255), 64/876 for 10-bit, 256/3504 for 12-bit. A fixed
 # 10-bit pair put every 8-bit probe code below black, i.e. a 0-nit target.
 my $depth_scale=($input_max+1)/256;
 my $black=($signal_range eq "limited") ? 16*$depth_scale : 0;
 my $span=($signal_range eq "limited") ? 219*$depth_scale : 1023;
 my $code=$r; # grey: r=g=b, just use r
 my $norm=$input_max > 0 ? ($code/$input_max) : 0;
 my $fraction=($signal_range eq "limited") ? (($code-$black)/$span) : $norm;
 $fraction=0 if($fraction < 0);
 $fraction=1 if($fraction > 1);
 my $target_nits=st2084_pq_to_linear($fraction)*10000;
 my $peak=$peak_luminance+0;
 $peak=10000 if(!defined($peak) || $peak <= 0);
 $target_nits=$peak if($target_nits > $peak);
 return $target_nits;
}

# --- Mid-tone trim -------------------------------------------------------
# The shadow correction above only pulls the 5-30% greys DOWN, to within 5%.
# A C2 run on 3 December 2026 finished it "converged" and then verified
# 2-3% low from 30% to 65% video (dE ITP 1.7-2.2 at 30/35/50/60%) and 2%
# high at 25%, although the greyscale stage had left every anchor within
# 0.7% in calibration mode. The trim below measures those greys once in PQ
# mode, moves the tone curve, and measures the moved greys again.
#
# It needs no zone probe. The greyscale stage made the committed curve a 2.2
# power of the DPG index (output = peak * (index/1023)^2.2), so a grey that
# reads Y is being sampled at index 1023*(Y/peak)^(1/2.2), and the curve
# value it needs is the one the committed curve holds at the index of its
# target luminance. On that run the index found this way sat inside every
# bracket the zone probe measured for 10% to 30%.

# DPG index whose calibrated output is $y cd/m2 on a panel peaking at $peak.
sub hdr20_postcal_trim_index {
 my ($y,$peak)=@_;
 return undef if(!defined($y) || !defined($peak) || $y+0 <= 0 || $peak+0 <= 0);
 my $v=($y/$peak)**(1/2.2);
 $v=1 if($v > 1);
 return 1023*$v;
}

# Luminance where the TV's own highlight roll-off starts for content mastered
# at $max_luma. The tone-map upload sends roll-off points of 70/60/50% of the
# panel peak for 1000/4000/10000 cd/m2 masters (lg_hdr_tone_map_upload_workflow
# in pgenerator-lg). Greys above it are shaped by that roll-off, which depends
# on the content's mastering level; the DPG is shared by all content, so the
# trim leaves them alone.
sub hdr20_postcal_trim_ceiling_nits {
 my ($peak,$max_luma)=@_;
 $peak=defined($peak) ? $peak+0 : 0;
 return 0 if($peak <= 0);
 $max_luma=(defined($max_luma) && $max_luma+0 > 0) ? $max_luma+0 : 1000;
 return $peak if($max_luma <= $peak);
 my $pct=($max_luma <= 1000) ? 70 : (($max_luma <= 4000) ? 60 : 50);
 return $peak*$pct/100;
}

# A grey probe step for $ire% video, built from the stage's 5% probe step.
sub hdr20_postcal_grey_step {
 my ($step,$ire,$name)=@_;
 my $input_max=(defined($step->{"input_max"}) && $step->{"input_max"}+0 > 0) ? ($step->{"input_max"}+0) : 1023;
 my $full=(defined($step->{"pattern_signal_range"}) && $step->{"pattern_signal_range"} eq "2") ? 1 : 0;
 my $code;
 if($input_max >= 1023) {
  # 64 to 940 in 10 bits, 256 to 3760 in the 12 bits of Dolby Vision.
  my $scale=($input_max+1)/1024;
  $code=$full ? int($ire/100*$input_max+0.5) : int((64 + $ire/100*876)*$scale + 0.5);
 } else {
  $code=$full ? int($ire/100*$input_max+0.5) : int(16 + $ire/100*219 + 0.5);
 }
 my $out={ %{$step} };
 $out->{"r"}=$code; $out->{"g"}=$code; $out->{"b"}=$code;
 $out->{"ire"}=$ire; $out->{"stimulus"}=$ire;
 $out->{"signal_r_pct"}=$ire; $out->{"signal_g_pct"}=$ire; $out->{"signal_b_pct"}=$ire;
 $out->{"name"}=$name;
 $out->{"phase"}="postcal_shadow";
 return $out;
}

# Resample a planar 3072-value DPG so that index j of each [j,u] node takes
# the value the input holds at index u. Between nodes the index map is
# linear; it is the identity at and below three quarters of the first node,
# and at the top entry. Nodes that would make the map fold back are dropped,
# so a rising curve stays rising. With $scale_below the part under the first
# node moves in proportion with it instead. Returns a NEW array.
sub hdr20_postcal_trim_warp {
 my ($dpg,$nodes,$scale_below)=@_;
 return undef if(ref($dpg) ne "ARRAY" || scalar(@{$dpg}) != 3072 || ref($nodes) ne "ARRAY");
 my @sorted=sort { $a->[0] <=> $b->[0] }
  grep { ref($_) eq "ARRAY" && defined($_->[0]) && defined($_->[1])
   && $_->[0]+0 > 1 && $_->[0]+0 < 1022 && $_->[1]+0 > 1 && $_->[1]+0 < 1022 } @{$nodes};
 return [ @{$dpg} ] if(!scalar(@sorted));
 my $lo=$scale_below ? 0 : int(0.75*$sorted[0]->[0]);
 my @map=([$lo,$lo]);
 foreach my $node (@sorted) {
  next if($node->[0]+0 < $map[-1]->[0]+2 || $node->[1]+0 <= $map[-1]->[1]);
  push @map,[$node->[0]+0,$node->[1]+0];
 }
 push @map,[1023,1023];
 my @out=(0) x 3072;
 my $seg=0;
 for(my $k=0;$k<1024;$k++) {
  my $w=$k;
  if($k > $lo && $k < 1023) {
   $seg++ while($seg < scalar(@map)-2 && $k > $map[$seg+1]->[0]);
   my ($n0,$n1)=($map[$seg],$map[$seg+1]);
   $w=$n0->[1]+($k-$n0->[0])*($n1->[1]-$n0->[1])/($n1->[0]-$n0->[0]);
  }
  $w=0 if($w < 0);
  $w=1023 if($w > 1023);
  my $i0=int($w);
  my $i1=($i0 < 1023) ? $i0+1 : 1023;
  my $f=$w-$i0;
  for(my $channel=0;$channel<3;$channel++) {
   my $base=$channel*1024;
   $out[$base+$k]=int($dpg->[$base+$i0]+($dpg->[$base+$i1]-$dpg->[$base+$i0])*$f+0.5);
  }
 }
 $out[0]=0; $out[1024]=0; $out[2048]=0;
 return \@out;
}

# Next curve index to try for a grey sampled at index $j. $u_prev is the index
# whose value it used for the latest read $y_prev; $y_first was read with the
# untouched curve (u = j). Once the curve has moved far enough to measure it,
# the local exponent comes from those two reads; before that it is the 2.2
# the curve was calibrated to. The move is held within $limit of $j.
sub hdr20_postcal_trim_next_index {
 my ($j,$u_prev,$y_first,$y_prev,$target,$limit)=@_;
 return $j if(!defined($j) || $j+0 <= 0 || !defined($y_prev) || $y_prev+0 <= 0 || !defined($target) || $target+0 <= 0);
 $u_prev=$j if(!defined($u_prev) || $u_prev+0 <= 0);
 my $g=2.2;
 if(defined($y_first) && $y_first+0 > 0 && abs(log($u_prev/$j)) > 0.004) {
  my $est=log($y_prev/$y_first)/log($u_prev/$j);
  $g=$est if($est >= 1.2 && $est <= 4.0);
 }
 my $u=$u_prev*($target/$y_prev)**(1/$g);
 $limit=0.06 if(!defined($limit) || $limit+0 <= 0);
 $u=$j*(1+$limit) if($u > $j*(1+$limit));
 $u=$j*(1-$limit) if($u < $j*(1-$limit));
 return $u;
}

# Run the mid-tone trim on $a{dpg} (the curve the shadow correction settled
# on). Returns ($dpg_out,$info): the trimmed curve when a measured pass beat
# the starting point, otherwise the input. Never dies except on cancel.
#   bind      => coderef($dpg) -> (resp,bound,msg), the stage's single-socket bind
#   bound_dpg => curve currently bound on the panel, if known
#   bound_y   => { ire => Y } read on bound_dpg in the last shadow pass
sub hdr20_postcal_run_trim {
 my (%arg)=@_;
 my ($config,$state,$dpg,$peak)=($arg{"config"},$arg{"state"},$arg{"dpg"},$arg{"peak"});
 my $info={ status => "skipped", passes => 0, anchors => [], note => "" };
 return ($dpg,$info) if(ref($config) ne "HASH" || ref($dpg) ne "ARRAY" || scalar(@{$dpg}) != 3072 || ref($arg{"bind"}) ne "CODE");
 my $enable=$config->{"lg_autocal_hdr20_postcal_trim_enable"};
 $enable=1 if(!defined($enable) || $enable eq "");
 if(!($enable+0)) { $info->{"note"}="disabled"; return ($dpg,$info); }
 if(!defined($peak) || $peak+0 <= 0) { $info->{"note"}="no peak luminance"; return ($dpg,$info); }
 my $tol=$config->{"lg_autocal_hdr20_postcal_trim_tol"};
 $tol=0.01 if(!defined($tol) || $tol+0 <= 0);
 $tol=$tol+0;
 my $max_passes=$config->{"lg_autocal_hdr20_postcal_trim_max_passes"};
 $max_passes=2 if(!defined($max_passes) || $max_passes+0 < 1);
 $max_passes=int($max_passes+0);
 $max_passes=4 if($max_passes > 4);
 my $target_lift=(defined($arg{"target_lift"}) && $arg{"target_lift"}+0 > 0) ? $arg{"target_lift"}+0 : 1.0;
 my $settle_ms=(defined($arg{"settle_ms"}) && $arg{"settle_ms"}+0 >= 100) ? $arg{"settle_ms"}+0 : 3500;
 my $list=$config->{"lg_autocal_hdr20_postcal_trim_anchors"};
 $list="20,25,30,35,40,45,50,55,60,65" if(!defined($list) || $list eq "");
 my $ceiling=hdr20_postcal_trim_ceiling_nits($peak,$config->{"max_luma"});
 my (@ires,%step,%tgt);
 foreach my $raw (split(/,/,$list)) {
  next if($raw !~ /^\s*(\d+(?:\.\d+)?)\s*$/);
  my $ire=$1+0;
  next if($ire < 15 || $ire > 95 || exists($step{$ire}));
  my $s=hdr20_postcal_grey_step($arg{"probe_step"},$ire,"HDR20 post-cal mid-tone ".$ire."% grey");
  my $nits=hdr20_postcal_target5_for_step($s,$peak);
  next if($nits <= 0 || $nits > 0.95*$ceiling);
  $step{$ire}=$s;
  $tgt{$ire}=$nits*$target_lift;
  push @ires,$ire;
 }
 @ires=sort { $a <=> $b } @ires;
 if(!scalar(@ires)) { $info->{"note"}="no grey below the roll-off to trim"; return ($dpg,$info); }
 $info->{"anchors"}=[ @ires ];
 $info->{"tolerance"}=$tol;
 my $publish=sub {
  my ($pass,$lifts)=@_;
  my $progress=shadow_fix_progress($state,stage=>"trim",steps_total=>3,anchors=>[ @ires ],tol=>$tol+0,
   target_lift=>$target_lift+0,pass=>$pass+0,max_passes=>$max_passes+1);
  if(ref($progress) eq "HASH" && ref($lifts) eq "HASH") {
   $progress->{"lifts"}={} if(ref($progress->{"lifts"}) ne "HASH" || $pass == 1);
   $progress->{"lifts"}->{$pass}={ map { $_ => sprintf("%.4f",$lifts->{$_})+0 } keys %{$lifts} };
  }
  write_state($state);
 };
 my $read=sub {
  my ($ire)=@_;
  die "cancelled\n" if(cancelled());
  my ($reading,$error)=read_step($config,$step{$ire},$state);
  die "cancelled\n" if(($error||"") eq "cancelled" || cancelled());
  return undef if($error || !$reading);
  my $xyz=reading_xyz($reading);
  my $y=(ref($xyz) eq "ARRAY") ? ($xyz->[1]+0) : 0;
  return ($y > 0) ? $y : undef;
 };
 $state->{"phase"}="postcal_shadow";
 $state->{"current_name"}="HDR20 post-cal mid-tone trim";
 $state->{"message"}="Reading the mid-tone greys against the PQ curve";
 shadow_fix_progress($state,lifts=>{});
 $publish->(1,{});

 # First reads, on the curve as the shadow correction left it. The last
 # shadow pass already read 20/25/30% on that curve when it is the one the
 # panel still holds, so those are not read again.
 my $bound_y=(ref($arg{"bound_y"}) eq "HASH" && ref($arg{"bound_dpg"}) eq "ARRAY"
  && join(",",@{$arg{"bound_dpg"}}) eq join(",",@{$dpg})) ? $arg{"bound_y"} : undef;
 if(!$bound_y) {
  my ($resp,$bound,$msg)=$arg{"bind"}->($dpg);
  if(!$bound) { $info->{"note"}="bind not real (".($msg||"").")"; return ($dpg,$info); }
  select(undef,undef,undef,$settle_ms/1000.0);
 }
 my (%y_first,%y_last,%j,%u,%lift);
 foreach my $ire (@ires) {
  my $y=($bound_y && defined($bound_y->{$ire}) && $bound_y->{$ire}+0 > 0) ? $bound_y->{$ire}+0 : $read->($ire);
  next if(!defined($y));
  $y_first{$ire}=$y; $y_last{$ire}=$y;
  $j{$ire}=hdr20_postcal_trim_index($y,$peak);
  $u{$ire}=$j{$ire};
  $lift{$ire}=$y/$tgt{$ire}*$target_lift;
  $publish->(1,\%lift);
 }
 my @read_ok=grep { defined($y_first{$_}) } @ires;
 my $err=sub { my ($ire)=@_; return abs($y_last{$ire}/$tgt{$ire}-1); };
 # Greys more than 12% out are not a trim: something else is wrong there.
 my @active=grep { $err->($_) > $tol && $err->($_) <= 0.12 } @read_ok;
 $info->{"lifts_before"}={ map { $_ => sprintf("%.4f",$lift{$_})+0 } @read_ok };
 my $worst=sub { my $w=0; foreach my $ire (@active) { my $e=$err->($ire); $w=$e if($e > $w); } return $w; };
 my $worst_before=$worst->();
 $info->{"worst_before"}=$worst_before;
 log_line("HDR20 post-cal mid-tone trim: start ".join(" ",map { $_."%=".sprintf("%.3f",$lift{$_}) } @read_ok)
  ." (tolerance ".sprintf("%.3f",$tol).", ".scalar(@active)." to trim)");
 if(!scalar(@active)) {
  $info->{"status"}="within_tolerance";
  $info->{"worst_after"}=$worst_before;
  return ($dpg,$info);
 }
 # Greys between half the tolerance and the tolerance get the same one-step
 # move, so the curve does not kink around them, but they are not re-read:
 # the move is under 1% and the greys beside them check the same model.
 foreach my $ire (grep { $err->($_) > $tol/2 && $err->($_) <= $tol } @read_ok) {
  $u{$ire}=hdr20_postcal_trim_next_index($j{$ire},$j{$ire},$y_first{$ire},$y_first{$ire},$tgt{$ire},0.06);
 }
 my $best_dpg=$dpg;
 my $best_worst=$worst_before;
 my @todo=@active;
 for(my $pass=1; $pass<=$max_passes && scalar(@todo); $pass++) {
  foreach my $ire (@todo) {
   $u{$ire}=hdr20_postcal_trim_next_index($j{$ire},$u{$ire},$y_first{$ire},$y_last{$ire},$tgt{$ire},0.06);
  }
  my $candidate=hdr20_postcal_trim_warp($dpg,[ map { [$j{$_},$u{$_}] } @read_ok ]);
  $candidate=hdr20_postcal_monotone_clamp($candidate) if($candidate);
  last if(!$candidate);
  $state->{"message"}="Re-committing the tone curve and re-reading ".scalar(@todo)." mid-tone greys (pass $pass)";
  $publish->($pass+1,{});
  my ($resp,$bound,$msg)=$arg{"bind"}->($candidate);
  if(!$bound) { $info->{"note"}.="pass $pass: bind not real (".($msg||"")."); "; last; }
  select(undef,undef,undef,$settle_ms/1000.0);
  my $failed=0;
  my %pass_lift;
  foreach my $ire (@todo) {
   my $y=$read->($ire);
   if(!defined($y)) { $info->{"note"}.="pass $pass: ".$ire."% read failed; "; $failed=1; last; }
   $y_last{$ire}=$y;
   $pass_lift{$ire}=$y/$tgt{$ire}*$target_lift;
   $publish->($pass+1,\%pass_lift);
  }
  last if($failed);
  $info->{"passes"}=$pass;
  my $w=$worst->();
  log_line("HDR20 post-cal mid-tone trim: pass $pass ".join(" ",map { $_."%=".sprintf("%.3f",$pass_lift{$_}) } @todo)
   ." worst ".sprintf("%.3f",$w)." (was ".sprintf("%.3f",$best_worst).")");
  if($w < $best_worst) {
   $best_worst=$w;
   $best_dpg=$candidate;
   $info->{"lifts_after"}={ map { $_ => sprintf("%.4f",$y_last{$_}/$tgt{$_}*$target_lift)+0 } @read_ok };
  }
  @todo=grep { $err->($_) > $tol } @todo;
 }
 $info->{"worst_after"}=$best_worst;
 if($best_dpg == $dpg) {
  $info->{"status"}="reverted";
  $info->{"note"}.="no measured pass improved on the starting curve; kept it.";
 } else {
  $info->{"status"}=($best_worst <= $tol) ? "converged" : "best_effort";
 }
 return ($best_dpg,$info);
}

# --- Tone mapping fix ----------------------------------------------------
# When calibration mode ends the TV puts its HDR tone mapping back on, and the
# greys the greyscale stage left on target no longer are: near black they can
# come out far too bright and the mid-tones a few percent dark. This measures
# every grey from 5% up to the TV's roll-off on the finished calibration and
# moves the tone curve until they are on target, up or down.
#
# Each grey's place on the curve follows from its own reading, as in the trim
# above, so nothing has to be searched for. On the C2 run of 23 December 2026
# that place fell inside all six brackets the zone probe measured, and it
# predicted the 10% and 15% readings of every pass within 0.7%.

# How far off a grey may stay. The meter repeats to about 1.5% at 5% grey.
sub hdr20_postcal_tone_tol {
 my ($ire,$tol)=@_;
 $tol=0.01 if(!defined($tol) || $tol+0 <= 0);
 return $tol*($ire <= 7 ? 3 : $ire <= 12 ? 2 : $ire <= 17 ? 1.5 : 1);
}

# How strongly light follows the curve before a grey's own response is known.
# It was calibrated to 2.2, but measured moves answered with 2.3 to 3.4, and
# 5% with about 3.5 because the panel is close to its cut-off there.
sub hdr20_postcal_tone_exponent {
 my ($ire)=@_;
 return $ire <= 7 ? 3.0 : 2.5;
}

# Next curve index for a grey sampled at $j. The exponent moves from the
# expected one to the measured one as the move grows past what noise can hide.
sub hdr20_postcal_tone_next_index {
 my ($ire,$j,$u_prev,$y_first,$y_prev,$target)=@_;
 my $g=hdr20_postcal_tone_exponent($ire);
 my $moved=log($u_prev/$j);
 if(abs($moved) > 0.002 && $y_first > 0 && $y_prev > 0) {
  my $own=log($y_prev/$y_first)/$moved;
  $own=1.5 if($own < 1.5);
  $own=5 if($own > 5);
  my $trust=abs($moved)/($ire <= 7 ? 0.04 : 0.02);
  $trust=1 if($trust > 1);
  $g+=($own-$g)*$trust;
 }
 my $limit=$ire <= 30 ? 0.20 : 0.08;
 my $u=$u_prev*($target/$y_prev)**(1/$g);
 $u=$j*(1+$limit) if($u > $j*(1+$limit));
 $u=$j*(1-$limit) if($u < $j*(1-$limit));
 return $u;
}

# Returns ($dpg_out,$info). $info->{status}:
#   within_tolerance  nothing to correct
#   converged / best_effort  corrected; the curve holds the best measured
#                     position of every grey
#   reverted          no grey measured better, $dpg_out is the curve passed in
#   unresponsive      a grey did not answer as the curve predicts
#   failed            the starting curve could not be bound or read
# Dies only on cancel.
sub hdr20_postcal_run_tone_fix {
 my (%arg)=@_;
 my ($config,$state,$dpg,$peak)=($arg{"config"},$arg{"state"},$arg{"dpg"},$arg{"peak"});
 my $info={ status=>"failed", method=>"tone", passes=>0, reads=>0, anchors=>[], note=>"" };
 return ($dpg,$info) if(!defined($peak) || $peak+0 <= 0 || ref($dpg) ne "ARRAY" || scalar(@{$dpg}) != 3072);
 my $tol=$config->{"lg_autocal_hdr20_postcal_trim_tol"};
 my $max_passes=int($config->{"lg_autocal_hdr20_postcal_tone_max_passes"}||4);
 $max_passes=6 if($max_passes > 6);
 my $lift_goal=$arg{"target_lift"}||1;
 my $settle_ms=$arg{"settle_ms"}||3500;
 my $list=$config->{"lg_autocal_hdr20_postcal_tone_anchors"}||"5,10,15,20,25,30,35,40,45,50,55,60,65";
 my $ceiling=hdr20_postcal_trim_ceiling_nits($peak,$config->{"max_luma"});
 my (@ires,%step,%target,%tol);
 foreach my $ire (sort { $a <=> $b } grep { /^\d+(?:\.\d+)?$/ && $_ >= 4 && $_ <= 95 } split(/\s*,\s*/,$list)) {
  next if($step{$ire});
  my $s=hdr20_postcal_grey_step($arg{"probe_step"},$ire,"HDR20 post-cal ".$ire."% grey");
  my $nits=hdr20_postcal_target5_for_step($s,$peak);
  next if($nits <= 0 || $nits > 0.95*$ceiling);
  $s->{"dv_absolute_target_y"}=$nits if(lc($config->{"signal_mode"}||"") eq "dv");
  $step{$ire}=$s; $target{$ire}=$nits*$lift_goal; $tol{$ire}=hdr20_postcal_tone_tol($ire,$tol);
  push @ires,$ire;
 }
 if(!@ires) { $info->{"note"}="no grey below the roll-off"; return ($dpg,$info); }
 $info->{"tolerance"}=$tol{$ires[-1]};

 # The run ends by smoothing the low end of the curve. Every curve is smoothed
 # before it is measured here, so what is measured is what stays on the TV.
 my $smooth=sub { my ($curve)=smooth_dpg_low_end($_[0]); return hdr20_postcal_monotone_clamp($curve); };
 my $start=$smooth->($dpg);
 my %lifts;
 my $publish=sub {
  my ($pass)=@_;
  shadow_fix_progress($state,stage=>"trim",method=>"tone",steps_total=>1,anchors=>[ map { $_+0 } @ires ],
   tol=>$tol{$ires[-1]}+0,tols=>{ map { $_=>$tol{$_}+0 } @ires },target_lift=>$lift_goal+0,
   pass=>$pass+0,max_passes=>$max_passes+1,lifts=>{ %lifts });
  write_state($state);
 };
 my $load=sub {
  my ($curve)=@_;
  my (undef,$bound,$message)=$arg{"bind"}->($curve);
  if(!$bound) { $info->{"note"}.="bind not real (".($message||"")."); "; return 0; }
  select(undef,undef,undef,$settle_ms/1000);
  return 1;
 };
 my $read=sub {
  my ($ire)=@_;
  die "cancelled\n" if(cancelled());
  my ($reading,$error)=read_step($config,$step{$ire},$state);
  die "cancelled\n" if(($error||"") eq "cancelled" || cancelled());
  $info->{"reads"}++;
  my $xyz=($error || !$reading) ? undef : reading_xyz($reading);
  my $y=ref($xyz) eq "ARRAY" ? ($xyz->[1]||0)+0 : 0;
  $info->{"note"}.=$ire."% read failed; " if($y <= 0);
  return $y > 0 ? $y : undef;
 };
 my $lift=sub { my ($ire,$y)=@_; return sprintf("%.4f",$y/$target{$ire}*$lift_goal)+0; };

 $state->{"phase"}="postcal_shadow";
 my $label=$arg{"label"}||"HDR10 tone mapping fix";
 $state->{"current_name"}=$label;
 $state->{"message"}="Measuring ".scalar(@ires)." greys with the TV's tone mapping on";
 $publish->(1);
 return ($dpg,$info) if(!$load->($start));
 my (%first,%last,%at,%u,%error,%best_u,%best_error,%moved);
 foreach my $ire (@ires) {
  my $y=$read->($ire);
  next if(!defined($y));
  $first{$ire}=$last{$ire}=$y;
  $at{$ire}=$u{$ire}=$best_u{$ire}=hdr20_postcal_trim_index($y,$peak);
  $error{$ire}=$best_error{$ire}=abs($y/$target{$ire}-1);
  $lifts{1}{$ire}=$lift->($ire,$y);
  $publish->(1);
 }
 my @ok=grep { defined($first{$_}) } @ires;
 return ($dpg,$info) if(scalar(@ok) < 0.75*scalar(@ires));
 $info->{"anchors"}=[ map { $_+0 } @ok ];
 $info->{"lifts_before"}={ %{$lifts{1}} };
 # Judged in multiples of each grey's own tolerance.
 my $worst=sub { my ($e)=@_; my ($w)=sort { $b <=> $a } map { $e->{$_} } @ok; return $w; };
 my $all_in=sub { my ($e)=@_; return !grep { $e->{$_} > $tol{$_} } @ok; };
 $info->{"worst_before"}=$worst->(\%error);
 log_line("$label: start ".join(" ",map { $_."%=".sprintf("%.3f",$lifts{1}{$_}) } @ok));
 my $curve=sub { my ($to)=@_; return $smooth->(hdr20_postcal_trim_warp($start,[ map { [$at{$_},$to->{$_}] } @ok ],1)); };
 # A grey this far out is not a tone mapping error.
 my @fixable=grep { $best_error{$_} <= ($_ <= 30 ? 0.60 : 0.20) } @ok;

 for(my $pass=1;$pass<=$max_passes;$pass++) {
  my @todo=grep { $error{$_} > $tol{$_} } @fixable;
  last if(!@todo);
  # Small errors get their first move too, so the curve does not bend around
  # them, but moves under 1% are not worth a reading.
  my @nudge=$pass == 1 ? grep { $error{$_} > $tol{$_}/2 && $error{$_} <= $tol{$_} } @fixable : ();
  foreach my $ire (@todo,@nudge) {
   $u{$ire}=hdr20_postcal_tone_next_index($ire,$at{$ire},$u{$ire},$first{$ire},$last{$ire},$target{$ire});
  }
  $best_u{$_}=$u{$_} foreach(@nudge);
  # A dark grey that was on target can be pulled along when the curve beside
  # it moves a lot, so it is read again too.
  my %listed=map { $_=>1 } @todo;
  my @beside;
  for(my $i=0;$pass == 1 && $i<@ok;$i++) {
   next if($listed{$ok[$i]} || $ok[$i] > 30);
   push @beside,$ok[$i] if(grep { $_ >= 0 && $_ < @ok && abs($u{$ok[$_]}/$at{$ok[$_]}-1) > 0.02 } ($i-1,$i+1));
  }
  @todo=sort { $a <=> $b } (@todo,@beside);
  $state->{"message"}="Loading the corrected tone curve and reading ".scalar(@todo)." greys again";
  $publish->($pass+1);
  last if(!$load->($curve->(\%u)));
  $info->{"passes"}=$pass;
  my @stuck;
  foreach my $ire (@todo) {
   my $y=$read->($ire);
   next if(!defined($y));
   $last{$ire}=$y;
   $error{$ire}=abs($y/$target{$ire}-1);
   $lifts{$pass+1}{$ire}=$lift->($ire,$y);
   $publish->($pass+1);
   # Beside a grey that moved, only this reading says where it is now.
   if($error{$ire} < $best_error{$ire} || grep { $_ == $ire } @beside) { $best_error{$ire}=$error{$ire}; $best_u{$ire}=$u{$ire}; }
   next if($moved{$ire}++);
   # The first move is judged once: less than a quarter of the expected
   # answer to a move the meter cannot miss means the place is wrong.
   my $expected=2.2*log($u{$ire}/$at{$ire});
   push @stuck,$ire if(abs($expected) > 3*$tol{$ire} && log($y/$first{$ire})/$expected < 0.25);
  }
  log_line("$label: pass $pass ".join(" ",map { $_."%=".sprintf("%.3f",$lifts{$pass+1}{$_}) } grep { defined($lifts{$pass+1}{$_}) } @todo));
  if(@stuck) {
   $info->{"status"}="unresponsive";
   $info->{"note"}.=join("/",@stuck)."% did not follow the curve; ";
   return ($dpg,$info);
  }
 }

 $info->{"worst_after"}=$worst->(\%best_error);
 $info->{"lifts_after"}={ map { my $ire=$_; my ($p)=grep { defined($lifts{$_}{$ire}) && abs(abs($lifts{$_}{$ire}/$lift_goal-1)-$best_error{$ire}) < 0.0002 } sort { $b <=> $a } keys %lifts; $ire=>$lifts{$p||1}{$ire} } @ok };
 my $changed=grep { abs($best_u{$_}-$at{$_}) > 1e-6 } @ok;
 if(!$changed) {
  $info->{"status"}=$all_in->(\%best_error) ? "within_tolerance" : "reverted";
  return ($dpg,$info);
 }
 $info->{"status"}=$all_in->(\%best_error) ? "converged" : "best_effort";
 return ($curve->(\%best_u),$info);
}

# The shadow fix of Dolby Vision, run on its own after the greyscale curve and
# the Dolby Vision profile are on the TV. The TV takes neither a 3D LUT nor a
# tone map in Dolby Vision, so the 1D curve is the only thing corrected. The
# greys are read in the Absolute map mode, which is how the picture is watched.
# The zone probe is made for the HDR10 tone mapping, so it is not a fallback
# here: when the greys do not follow the curve, the calibrated curve is kept.
sub run_dv_shadow_fix {
 my ($config)=@_;
 my $started_at=int(time()*1000);
 my $label="Dolby Vision tone mapping fix";
 # Dolby Vision patches are 12-bit limited codes, whatever range the RGB
 # tunnel around them uses.
 $config->{"signal_mode"}="dv";
 $config->{"pattern_signal_range"}="1";
 my $state={
  status=>"running",autocal3d=>json_true(),shadow_fix_only=>json_true(),signal_mode=>"dv",
  method=>"imported",started_at=>$started_at,current_step=>0,total_steps=>0,
  current_name=>"Preparing Tone Mapping Shadow Fix...",message=>"Loading the calibrated tone curve",
  readings=>[],steps=>[],upload_retry_available=>json_false(),
  shadow_fix_progress=>{ standalone=>json_true(),stage=>"prepare" },
 };
 $state->{"full_autocal_run_id"}=$config->{"full_autocal_run_id"} if(($config->{"full_autocal_run_id"}||"") ne "");
 write_state($state);

 my $dpg=$config->{"full_workflow_dpg_data"};
 my $peak=($config->{"full_workflow_peak_luminance"}||0)+0;
 my $touched=0;
 my $retry_wait=defined($config->{"dv_shadow_retry_wait_seconds"}) ? $config->{"dv_shadow_retry_wait_seconds"}+0 : 3;
 # A 2026 C6 leaves calibration mode without a usable reply. The picture tells:
 # in the Absolute map mode a 20% grey is 2.4 cd/m2, in calibration mode it
 # follows gamma 2.2 of the peak and is many times brighter.
 my $left_calibration=sub {
  my $step=hdr20_postcal_grey_step({ input_max=>4095,pattern_signal_range=>"1",kind=>"white" },20,"20% grey, checking calibration mode");
  my $normal=hdr20_postcal_target5_for_step($step,$peak);
  my $held=$peak*0.2**2.2;
  return 0 if($normal <= 0 || $held < 3*$normal);
  $step->{"dv_absolute_target_y"}=$normal;
  select(undef,undef,undef,2);
  my ($reading,$error)=read_step($config,$step,$state);
  my $xyz=($error || !$reading) ? undef : reading_xyz($reading);
  my $y=ref($xyz) eq "ARRAY" ? ($xyz->[1]||0)+0 : 0;
  my $left=($y > 0.25*$normal && $y*$y < $normal*$held) ? 1 : 0;
  log_line(sprintf("%s: no confirmation that calibration mode ended; 20%% grey reads %.3f cd/m2 (%.2f outside calibration mode, about %.0f or more in it), so the TV %s",
   $label,$y,$normal,$held,$left ? "left it" : "is not taken to have left it"));
  return $left;
 };
 my $bind=sub {
  my ($curve,%extra)=@_;
  return (undef,0,"invalid dpg") if(ref($curve) ne "ARRAY" || scalar(@{$curve}) != 3072);
  my ($resp,$measured);
  foreach my $attempt (1,2) {
   # The TV refuses calibration mode from an idle screen, and a refused start
   # still takes the curve and then ignores it. A mid grey keeps Dolby Vision up.
   api_json("POST","/api/pattern",{ name=>"gray50",signal_mode=>"dv",max_luma=>$config->{"max_luma"}||1000,allow_after_stop=>json_true() },10);
   select(undef,undef,undef,1.5);
   $touched=1;
   my %write=(
    picture_mode=>$config->{"picture_mode"}||"",ddc_layout=>"hdr20",signal_mode=>"dv",dpg_data=>$curve,
    keep_calibration_mode=>json_false(),calibration_mode_active=>json_false(),helper_timeout=>90,%extra,
   );
   $resp=api_json("POST","/api/lg/1d-dpg/upload",{%write},120);
   last if(cancelled() || ref($resp) ne "HASH" || ($resp->{"error_code"}||"") ne "lg-calibration-end-unconfirmed");
   # A start the TV refused means it ignored the curve, whatever the screen shows.
   if(ref($resp->{"cal_start_response"}) eq "HASH" && ($resp->{"cal_start_response"}{"type"}||"") eq "response" && $left_calibration->()) {
    my $noted=api_json("POST","/api/lg/1d-dpg/upload",{%write,end_confirmed_by_measurement=>json_true()},30);
    if(ref($noted) eq "HASH" && ($noted->{"status"}||"") eq "ok") {
     $resp={%{$noted},cal_start_response=>$resp->{"cal_start_response"}};
     $measured=1;
     last;
    }
   }
   # The TV can miss the reply that ends calibration mode. The whole write,
   # with its own start and end, is sent once more.
   last if($attempt == 2 || cancelled());
   log_line("$label: the TV did not confirm the end of calibration mode; sending the curve once more");
   select(undef,undef,undef,$retry_wait);
  }
  preserve_unconfirmed_lg_calibration_session($state,$resp,"Dolby Vision tone curve write");
  return ($resp,0,"no response") if(ref($resp) ne "HASH");
  my $msg=(ref($resp->{"message"}) eq "ARRAY") ? join(" ",@{$resp->{"message"}}) : ($resp->{"message"}||"");
  my $started=!$resp->{"cal_start_tolerated"} && ref($resp->{"cal_start_response"}) eq "HASH" && ($resp->{"cal_start_response"}{"type"}||"") eq "response";
  my $ended=$measured || (ref($resp->{"cal_end_response"}) eq "HASH" && ($resp->{"cal_end_response"}{"type"}||"") eq "response");
  $msg="the TV refused calibration mode" if(($resp->{"status"}||"") eq "ok" && !$started);
  my $bound=(($resp->{"status"}||"") eq "ok" && $started && $ended) ? 1 : 0;
  # A later write that ended its session settles an earlier unconfirmed end.
  delete @{$state}{qw(calibration_mode calibration_mode_end_unconfirmed calibration_end_retry_forbidden calibration_error_code calibration_recovery_required calibration_recovery_message)} if($bound);
  return ($resp,$bound,$msg);
 };
 my $done=sub {
  $state->{"completed_at"}=int(time()*1000);
  $state->{"elapsed_ms"}=$state->{"completed_at"}-$started_at;
  $state->{"elapsed_ms"}=0 if($state->{"elapsed_ms"} < 0);
  write_state($state);
 };

 eval {
  die "Tone Mapping Shadow Fix needs the saved tone curve for this picture mode\n" if(ref($dpg) ne "ARRAY" || scalar(@{$dpg}) != 3072);
  die "Tone Mapping Shadow Fix needs a measured peak luminance\n" if($peak <= 0);
  my $live=api_json("GET","/api/config",undef,10);
  die "Set the Dolby Vision map mode to Absolute before the shadow fix\n"
   if(ref($live) ne "HASH" || !defined($live->{"dv_map_mode"}) || "$live->{dv_map_mode}" ne "1");
  # The profile ends on bright patches, which lift the dark greys for a while.
  # Correcting that lift would leave them too dark once the panel has cooled.
  my $rest=defined($config->{"dv_shadow_rest_seconds"}) ? int($config->{"dv_shadow_rest_seconds"}) : 120;
  $rest=0 if(($config->{"display_type"}||"") !~ /oled/i);
  if($rest > 0) {
   api_json("POST","/api/pattern",{ name=>"patch",size=>100,r=>256,g=>256,b=>256,input_max=>4095,signal_mode=>"dv",
    signal_range=>"1",max_luma=>$config->{"max_luma"}||1000,allow_after_stop=>json_true() },10);
   for(my $left=$rest;$left > 0;$left--) {
    die "cancelled\n" if(cancelled());
    if($left == $rest || $left % 5 == 0) {
     $state->{"current_name"}="Panel cooldown before the shadow fix";
     $state->{"message"}="Panel cooldown before the shadow fix, $left s left";
     write_state($state);
    }
    select(undef,undef,undef,1);
   }
  }
  my $step={ r=>432,g=>432,b=>432,input_max=>4095,pattern_signal_range=>"1",kind=>"white",ire=>5,stimulus=>5 };
  my ($fixed,$fix)=hdr20_postcal_run_tone_fix(config=>$config,state=>$state,dpg=>$dpg,peak=>$peak,label=>$label,
   probe_step=>$step,bind=>$bind,settle_ms=>3500);
  log_line("$label: ".$fix->{"status"}." after ".$fix->{"reads"}." readings"
   .(defined($fix->{"worst_after"}) ? sprintf(", worst grey %.1f%% -> %.1f%% off",100*$fix->{"worst_before"},100*$fix->{"worst_after"}) : "")
   .($fix->{"note"} ne "" ? " (".$fix->{"note"}.")" : ""));
  my %result=(within_tolerance=>"self_gated",converged=>"converged",best_effort=>"best_effort",reverted=>"reverted");
  my $status=$result{$fix->{"status"}}||"failed";
  my $changed=$status eq "converged" || $status eq "best_effort";
  shadow_fix_progress($state,stage=>"finish");
  $state->{"current_name"}="Saving the tone curve";
  $state->{"message"}="Saving the corrected tone curve to the TV";
  write_state($state);
  my (undef,$bound,$message)=$bind->($changed ? $fixed : $dpg,($changed ? (
   archive_history=>json_true(),archive_variant=>"shadow_fix",archive_peak_luminance=>$peak,
   archive_run_id=>($config->{"full_autocal_run_id"}||$config->{"run_id"}||"")) : ()));
  die "The tone curve was not saved: ".($message||"no response")."\n" if(!$bound);
  my $shadow={ status=>$status,method=>"tone",trim=>$fix,passes=>($fix->{"passes"}||0)+1,note=>$fix->{"note"},
   best_worst=>$fix->{"worst_after"},baseline_worst=>$fix->{"worst_before"},tolerance=>$fix->{"tolerance"} };
  $state->{"hdr20_postcal_shadow"}=$shadow;
  PGAutomationProcessing::enforce($config,$state,$LG_3D_SETTINGS_EPOCH,\&api_json,\&log_line);
  $state->{"status"}=$state->{"phase"}="complete";
  $state->{"current_name"}="Tone Mapping Shadow Fix complete";
  $state->{"message"}=$status eq "failed" ? "The greys did not follow the curve, so the calibrated curve was kept."
   : hdr20_postcal_standalone_summary($shadow);
  shadow_fix_progress($state,stage=>"done",standalone=>json_true(),result=>$status,trim_result=>($fix->{"status"}||""),summary=>$state->{"message"});
  $done->();
  1;
 } or do {
  my $err=$@||"Tone Mapping Shadow Fix failed";
  $err=~s/[\r\n]+$//;
  # A pass can be on the TV when the fix ends early; the greyscale curve goes
  # back, unless the TV never confirmed leaving calibration mode.
  if($touched && !lg_calibration_end_retry_forbidden($state)) {
   my (undef,$back)=$bind->($dpg);
   $err.=$back ? "" : ". The calibrated curve could not be put back" if($err !~ /^cancelled$/i);
   log_line("$label: calibrated curve ".($back ? "restored" : "NOT restored"));
  }
  my $stopped=$err =~ /^cancelled$/i;
  $state->{"status"}=$state->{"phase"}=$stopped ? "cancelled" : "error";
  $state->{"current_name"}=$stopped ? "Tone Mapping Shadow Fix stopped" : "Tone Mapping Shadow Fix error";
  $state->{"message"}=$stopped ? "Tone Mapping Shadow Fix stopped" : $err;
  $done->();
 };
 api_json("POST","/api/pattern",{ name=>"stop" },10);
 return $state->{"status"} eq "complete" ? 0 : 1;
}

# The main HDR20 post-cal shadow correction subroutine. Runs early in the
# 3D worker (right before reset_3d_lut_to_unity_before_profile) so the
# corrected DPG is staged into the held cal session the 3D profiling +
# final tone-map upload both inherit. The panel-side flow it coordinates:
#   1. Greyscale left a held CAL_START with identity BT2020 gamut +
#      identity 3D LUT container + the converged DPG staged.
#   2. This sub BREAKS the held session with a single-socket BIND of
#      the base DPG (keep=false, cal_active=false) so the panel commits
#      the DPG and exits cal mode into PQ. Then it reads the 5% grey
#      probe in PQ (cal OFF), iteratively rolls the 0..25% DPG band down
#      and re-commits until the 5% lift lands inside tol.
#   3. ALWAYS RE-ESTABLISHES the held session before returning (unless
#      cancelled): opens a fresh CAL_START via 3d-lut/reset with identity
#      BT2020 gamut + identity 3D LUT container (held, cal_active=false),
#      then stages the corrected DPG via 1d-dpg/upload with
#      keep=true + cal_active=true. After this, the 3D profiling +
#      subsequent 3D LUT upload + final tone-map upload inherit a held
#      session with the corrected DPG staged -- the 3D LUT upload
#      replaces the identity container, and the final tone-map upload
#      binds the corrected DPG into the panel.
# Self-gating: an 8-bit run already reads ~1.0x so the loop exits on pass
# 1 with no change. NEVER blocks status=complete on failure -- every
# error path is eval-guarded and recorded in $state. Cancellation dies
# "cancelled\n" and propagates (no re-establish -- the whole cal is
# aborting).
sub run_hdr20_postcal_shadow_correction {
 my ($config,$state,$model)=@_;
 my $status={
  status => "skipped",
  passes => 0,
  lift_before => undef,
  lift_after => undef,
  m_counts => 0,
  reverted => json_false(),
  reestablished => json_false(),
  note => "",
 };
 return $status if(ref($config) ne "HASH");
 return $status if(lc(($config->{"signal_mode"}||"")) ne "hdr10");
 return $status if(!$config->{"lg_autocal_hdr20_postcal_shadow_enable"});
 # HDR20/full_workflow only -- this sub lives inside the 3D worker's
 # full autocal path. Standalone greyscale runs don't reach it.
 return $status if(!$config->{"full_workflow"});
 my $matrix_path=$config->{"lg_autocal_hdr20_postcal_shadow_matrix_path"} || "/etc/PGenerator/hdr20_postcal_shadow_matrix.json";
 my $band_top_ire=$config->{"lg_autocal_hdr20_postcal_shadow_band_top_ire"};
 $band_top_ire=25 if(!defined($band_top_ire) || $band_top_ire+0 <= 0);
 $band_top_ire=$band_top_ire+0;
 my $taper_top_ire=$config->{"lg_autocal_hdr20_postcal_shadow_taper_top_ire"};
 $taper_top_ire=30 if(!defined($taper_top_ire) || $taper_top_ire+0 <= 0);
 $taper_top_ire=$taper_top_ire+0;
 my $tol=$config->{"lg_autocal_hdr20_postcal_shadow_tol"};
 $tol=0.05 if(!defined($tol) || $tol+0 <= 0);
 $tol=$tol+0;
 $status->{"tolerance"}=$tol;
 my $max_passes=$config->{"lg_autocal_hdr20_postcal_shadow_max_passes"};
 $max_passes=6 if(!defined($max_passes) || $max_passes+0 < 1);
 $max_passes=int($max_passes+0);
 my $damp=$config->{"lg_autocal_hdr20_postcal_shadow_damp"};
 $damp=0.5 if(!defined($damp) || $damp+0 <= 0);
 $damp=$damp+0;
 my $gain=$config->{"lg_autocal_hdr20_postcal_shadow_gain"};
 $gain=180 if(!defined($gain));
 $gain=$gain+0;
 my $seed_counts_cfg=$config->{"lg_autocal_hdr20_postcal_shadow_seed_counts"};
 $seed_counts_cfg=0 if(!defined($seed_counts_cfg) || $seed_counts_cfg+0 < 0);
 $seed_counts_cfg=$seed_counts_cfg+0;
 # Optional aim-low bias: the trim runs on a HOT panel (right after the
 # greyscale stage's ~50 min of reads) and OLED low-IRE output rises a
 # few % as the panel cools, so a trim that converges at exactly 1.00
 # tends to chart +3-4% bright later. target_lift < 1 pre-compensates
 # (e.g. 0.97). Default 1.0 = off.
 my $target_lift=$config->{"lg_autocal_hdr20_postcal_shadow_target_lift"};
 $target_lift=1.0 if(!defined($target_lift) || $target_lift+0 <= 0);
 $target_lift=$target_lift+0;
 $target_lift=0.90 if($target_lift < 0.90);
 $target_lift=1.10 if($target_lift > 1.10);
 # Dynamic per-run zone probe (default ON): discover each anchor's true
 # post-cal sampling index on THIS panel in THIS run instead of trusting
 # the static zone-scale table. The table remains the prior (ladder
 # boundary placement + within-bracket placement) and the fallback when
 # a probe read fails or an anchor never responds.
 my $zone_probe=$config->{"lg_autocal_hdr20_postcal_shadow_zone_probe"};
 $zone_probe=1 if(!defined($zone_probe) || $zone_probe eq "");
 $zone_probe=$zone_probe+0 ? 1 : 0;

 # 0% IRE row of the DPG array. The HDR20 ladder's index 14 is 1.4%
 # IRE, so band_top in DPG-domain = 14 (1.4%->25% spans DPG indices
 # 14..257 in the standard HDR20 anchor map). Use the configured
 # band/taper *IRE* values to derive approximate DPG-domain edges:
 # 1023 indices cover 0..100%, so index = ire/100 * 1023.
 my $band_top=int(($band_top_ire/100)*1023+0.5);
 my $taper_top=int(($taper_top_ire/100)*1023+0.5);
 $band_top=14 if($band_top < 14);
 $taper_top=$band_top if($taper_top < $band_top);
 $taper_top=308 if($taper_top > 308);

 my $step=$config->{"postcal_shadow_probe_step"};
 return $status if(ref($step) ne "HASH" || !defined($step->{"r"}));
 $step->{"r"}+=0; $step->{"g"}+=0; $step->{"b"}+=0;
 $step->{"input_max"}=1023 if(!defined($step->{"input_max"}) || $step->{"input_max"}+0 <= 0);
 $step->{"input_max"}+=0;
 $step->{"pattern_signal_range"}=$config->{"pattern_signal_range"}||$config->{"signal_range"}||"1";
 $step->{"kind"}="white";
 $step->{"name"}="5% grey probe (post-cal shadow)";
 $step->{"ire"}=5;
 $step->{"stimulus"}=5;
 $step->{"signal_r_pct"}=5;
 $step->{"signal_g_pct"}=5;
 $step->{"signal_b_pct"}=5;
 $step->{"phase"}="postcal_shadow";

 # Snapshot the committed DPG (full_workflow_dpg_data preferred,
 # hdr20_1d_dpg_data as the legacy fallback). No snapshot = no correction
 # (and no re-establish -- nothing to stage back into the held session).
 my $dpg_base=undef;
 if(ref($config->{"full_workflow_dpg_data"}) eq "ARRAY" && scalar(@{$config->{"full_workflow_dpg_data"}}) == 3072) {
  $dpg_base=$config->{"full_workflow_dpg_data"};
 } elsif(ref($config->{"hdr20_1d_dpg_data"}) eq "ARRAY" && scalar(@{$config->{"hdr20_1d_dpg_data"}}) == 3072) {
  $dpg_base=$config->{"hdr20_1d_dpg_data"};
 }
 if(!defined($dpg_base)) {
  $status->{"status"}="skipped";
  $status->{"note"}="no committed DPG snapshot in config";
  $state->{"hdr20_postcal_shadow"}=$status;
  return $status;
 }
 my $peak=0;
 if(defined($config->{"full_workflow_peak_luminance"}) && $config->{"full_workflow_peak_luminance"}+0 > 0) {
  $peak=$config->{"full_workflow_peak_luminance"}+0;
 } elsif(defined($config->{"hdr20_1d_tonemap_peak_luminance"}) && $config->{"hdr20_1d_tonemap_peak_luminance"}+0 > 0) {
  $peak=$config->{"hdr20_1d_tonemap_peak_luminance"}+0;
 } elsif(ref($model) eq "HASH" && defined($model->{"white_y"}) && $model->{"white_y"}+0 > 0) {
  $peak=$model->{"white_y"}+0;
 }
 $status->{"peak_luminance"}=$peak;
 $state->{"hdr20_postcal_shadow"}=$status;

 # Helper closure: single-socket DPG BIND. Helper sends its own
 # CAL_START + DPG + CAL_END on its own websocket; the panel binds the
 # DPG and exits cal mode into PQ. Returns the response hash (or undef).
 # Real bind requires status "ok" AND both cal_start_response / cal_end_response
 # are real type=>"response" entries (the same proven check in
 # usr/bin/meter_lg_autocal.pl:15391).
 my $bind_dpg=sub {
  my ($dpg)=@_;
  return (undef,0,"invalid dpg") if(ref($dpg) ne "ARRAY" || scalar(@{$dpg}) != 3072);
  my $resp=api_json("POST","/api/lg/1d-dpg/upload",{
   picture_mode => $config->{"picture_mode"}||"",
   ddc_layout => "hdr20",
   signal_mode => "hdr10",
   dpg_data => $dpg,
   keep_calibration_mode => json_false(),
   calibration_mode_active => json_false(),
   helper_timeout => 90,
  },120);
  my $ok=0;
  my $bound=0;
  my $msg="";
  if(ref($resp) eq "HASH") {
   $ok=(($resp->{status}//"") eq "ok") ? 1 : 0;
   $msg=(ref($resp->{message}) eq "ARRAY") ? join(" ",@{$resp->{message}}) : ($resp->{message}||"");
   my $cs=(ref($resp->{"cal_start_response"}) eq "HASH" && ($resp->{"cal_start_response"}{"type"}//"") eq "response") ? 1 : 0;
   my $ce=(ref($resp->{"cal_end_response"}) eq "HASH" && ($resp->{"cal_end_response"}{"type"}//"") eq "response") ? 1 : 0;
   $bound=($ok && $cs && $ce) ? 1 : 0;
  } else {
   $msg="no response";
  }
  return ($resp,$bound,$msg);
 };

 # Helper closure: re-establish the held cal session the 3D profiling
 # needs. (1) 3d-lut/reset with BT2020_3D_LUT_DATA + keep=true +
 # cal_active=false -> opens CAL_START + uploads identity gamut + identity
 # 3D container, held. (2) 1d-dpg/upload with ddc_layout=hdr20 +
 # dpg_data=$corrected + keep=true + cal_active=true -> stages the
 # corrected DPG in the held session. After (1)+(2) the TV is back in
 # the held cal-ON state the 3D profiling + final tone-map upload both
 # expect, with the corrected DPG staged.
 my $reestablish=sub {
  my ($dpg)=@_;
  my $r_ok=0;
  my $d_ok=0;
  my $r_msg="";
  my $d_msg="";
  my $reset_resp=api_json("POST","/api/lg/3d-lut/reset",{
   picture_mode => $config->{"picture_mode"}||"",
   signal_mode => $config->{"signal_mode"}||"",
   upload_command => "BT2020_3D_LUT_DATA",
   keep_calibration_mode => json_true(),
   calibration_mode_active => json_false(),
   helper_timeout => 90,
  },120);
  if(ref($reset_resp) eq "HASH") {
   $r_ok=(($reset_resp->{status}//"") eq "ok") ? 1 : 0;
   $r_msg=(ref($reset_resp->{message}) eq "ARRAY") ? join(" ",@{$reset_resp->{message}}) : ($reset_resp->{message}||"");
  } else {
   $r_msg="no response";
  }
  my $dpg_resp=api_json("POST","/api/lg/1d-dpg/upload",{
   picture_mode => $config->{"picture_mode"}||"",
   ddc_layout => "hdr20",
   dpg_data => $dpg,
   keep_calibration_mode => json_true(),
   calibration_mode_active => json_true(),
   helper_timeout => 90,
  },120);
  if(ref($dpg_resp) eq "HASH") {
   $d_ok=(($dpg_resp->{status}//"") eq "ok") ? 1 : 0;
   $d_msg=(ref($dpg_resp->{message}) eq "ARRAY") ? join(" ",@{$dpg_resp->{message}}) : ($dpg_resp->{message}||"");
  } else {
   $d_msg="no response";
  }
  $state->{"postcal_shadow_reestablish_reset_ok"}=$r_ok ? json_true() : json_false();
  $state->{"postcal_shadow_reestablish_reset_message"}=$r_msg;
  $state->{"postcal_shadow_reestablish_dpg_ok"}=$d_ok ? json_true() : json_false();
  $state->{"postcal_shadow_reestablish_dpg_message"}=$d_msg;
  return ($r_ok && $d_ok) ? 1 : 0;
 };

 my $target5=hdr20_postcal_target5_for_step($step,$peak);
 my $lg_generation=(ref($config->{"lg_generation"}) eq "HASH") ? $config->{"lg_generation"} : undef;
 my $model_str=(ref($state) eq "HASH") ? ($state->{"signal_mode"}||"hdr10") : "hdr10";
 my ($M,$seed_entry,$seed_key)=hdr20_postcal_load_matrix($matrix_path,$lg_generation,$model_str,$seed_counts_cfg);
 # The seed is applied to the 5% anchor's first correction (the pass-2
 # counts) when it is the operator's configured seed_counts, or a
 # matrix entry found under this TV's series+model key that records
 # the same picture mode. Pass 1 must stay at zero counts because it is
 # the baseline the self-gate and revert-if-worse compare against; the
 # pass-1 read also decides whether the seed fires at all (only when
 # the anchor is lifted) and caps it at the gain step plus 60.
 my $seed_apply=0;
 my $seed_src="";
 my $seed_why="";
 if($M > 0) {
  my $tv_key=hdr20_postcal_matrix_key($lg_generation);
  my $run_pm=$config->{"picture_mode"}||"";
  if(ref($seed_entry) ne "HASH") {
   $seed_apply=1;
   $seed_src="configured seed_counts";
  } elsif($tv_key eq "" || $seed_key ne $tv_key) {
   $seed_why="matrix entry was matched by the fallback key '".$seed_key."', not this TV's series and model";
  } elsif(($seed_entry->{"picture_mode"}||"") eq "") {
   $seed_why="matrix entry for ".$seed_key." records no picture mode";
  } elsif(lc($seed_entry->{"picture_mode"}) ne lc($run_pm)) {
   $seed_why="matrix entry for ".$seed_key." is for picture mode '".$seed_entry->{"picture_mode"}."', this run is '".$run_pm."'";
  } else {
   $seed_apply=1;
   $seed_src="matrix entry ".$seed_key;
  }
 }

 # Measure + converge work lives inside an inner eval so any error in
 # this block leaves $corrected = $dpg_base (revert-safe default) and
 # the sub can still proceed to re-establish. Cancellation (die
 # "cancelled\n") propagates -- the whole cal is aborting and we don't
 # want to re-establish a session we're about to tear down.
 my $corrected=[ @{$dpg_base} ]; # default: corrected = base (revert-safe)
 # Per-anchor HDR20 low-band anchors: IRE -> DPG index. These are the
 # grey anchors the HDR20 ladder runs through; each anchor's lift
 # drives its OWN magnitude of roll-down in the new piecewise profile.
 # 30% is included because a C1 committed-state series read showed +3.8%
 # residual lift at 30% video with the band ending at 25% -- the lift
 # tail extends past the old band edge (35% read +1.3%, 40% +0.4%).
 my @anchor_ire=(5,10,15,20,25,30);
 # Post-cal (cal-mode OFF) DPG index mapping. The legal-expanded table
 # (ire/100*1023: 51/103/154/206/257) is only valid while cal mode is ON
 # (panel linearized to 2.2, DPG indexed by expanded video code). With PQ
 # processing re-applied the panel samples the DPG in a COMPRESSED domain
 # well below the expanded index -- and the compression is NOT a constant
 # ratio. Narrow-notch probes on the C1 (200-count notch, +-12 idx, read
 # per level) measured the true sampled zone per video level:
 #   5% -> idx ~26 (0.505x)   10% -> ~51 (0.50x)   15% -> ~65 (0.423x)
 #   20% -> ~84 (0.41x)       25% -> ~105 (0.41x)  30% -> ~126 (0.41x)
 # A notch at the old constant-0.5 index for 20% (102) crushed the 25%
 # read and left 20% untouched -- the constant scale places the 15-30%
 # anchors in the WRONG zones. Per-IRE zone scales below are the
 # C1-measured defaults; lg_autocal_hdr20_postcal_shadow_zone_scales
 # ("ire:scale,ire:scale,...") overrides per panel, and the legacy
 # lg_autocal_hdr20_postcal_shadow_index_scale remains the fallback for
 # any IRE missing from the table.
 my $idx_scale=$config->{"lg_autocal_hdr20_postcal_shadow_index_scale"};
 $idx_scale=0.5 if(!defined($idx_scale) || $idx_scale+0 <= 0);
 $idx_scale=$idx_scale+0;
 $idx_scale=0.25 if($idx_scale < 0.25);
 $idx_scale=1.0 if($idx_scale > 1.0);
 # 15% zone revised 0.423 -> 0.36 after the first zone-table run: the
 # loop pushed the idx-65 anchor to 101 counts with ~zero 15% response
 # (1.043 -> 1.037) while all real 15% movement tracked the idx-51
 # anchor's spillover -- the 15% patch samples ~idx 55, just above the
 # 10% zone.
 my %zone_scale=(5=>0.505,10=>0.50,15=>0.36,20=>0.41,25=>0.41,30=>0.41);
 my $zone_cfg=$config->{"lg_autocal_hdr20_postcal_shadow_zone_scales"};
 if(defined($zone_cfg) && $zone_cfg ne "") {
  foreach my $pair (split(/,/,$zone_cfg)) {
   my ($z_ire,$z_scale)=split(/:/,$pair);
   next if(!defined($z_ire) || !defined($z_scale));
   $z_ire=$z_ire+0; $z_scale=$z_scale+0;
   next if($z_ire <= 0 || $z_scale < 0.25 || $z_scale > 1.0);
   $zone_scale{$z_ire}=$z_scale;
  }
 }
 my @anchor_idx=map {
  my $scale=defined($zone_scale{$_}) ? $zone_scale{$_} : $idx_scale;
  int(($_/100)*1023*$scale+0.5);
 } @anchor_ire;
 # Build a probe step per anchor from the 5% probe step. The probe
 # carries input_max + pattern_signal_range + ire + stimulus + name;
 # only r=g=b change. Code math mirrors webui.pm's _pcode derivation:
 #   10-bit: code = (range=="2") ? round(ire/100*1023)
 #                          : round(64 + ire/100*876)
 #   8-bit:  code = (range=="2") ? round(ire/100*255)
 #                          : round(16 + ire/100*219)
 my $signal_range_eq="";
 $signal_range_eq="2" if(defined($step->{"pattern_signal_range"}) && $step->{"pattern_signal_range"} eq "2");
 my $anchor_input_max=(defined($step->{"input_max"}) && $step->{"input_max"}+0 > 0) ? ($step->{"input_max"}+0) : 1023;
 my @anchor_steps;
 for(my $ai=0; $ai<scalar(@anchor_ire); $ai++) {
  my $ire=$anchor_ire[$ai]+0;
  my $code;
  if($anchor_input_max+0 >= 1023) {
   $code=($signal_range_eq eq "2") ? int($ire/100*$anchor_input_max+0.5) : int(64 + $ire/100*876 + 0.5);
  } else {
   $code=($signal_range_eq eq "2") ? int($ire/100*$anchor_input_max+0.5) : int(16 + $ire/100*219 + 0.5);
  }
  my $astep={ %{$step} };
  $astep->{"r"}=$code; $astep->{"g"}=$code; $astep->{"b"}=$code;
  $astep->{"ire"}=$ire;
  $astep->{"stimulus"}=$ire;
  $astep->{"signal_r_pct"}=$ire;
  $astep->{"signal_g_pct"}=$ire;
  $astep->{"signal_b_pct"}=$ire;
  $astep->{"name"}="HDR20 post-cal shadow ".$ire."% grey probe";
  $astep->{"phase"}="postcal_shadow";
  push @anchor_steps, $astep;
 }
 # Per-anchor PQ targets (peak-clipped). Use the existing helper so
 # limited-range PQ math + peak-clip stays in one place.
 my @anchor_targets;
 for my $astep (@anchor_steps) {
  push @anchor_targets, hdr20_postcal_target5_for_step($astep,$peak);
 }
 my $best_worst=1e9;
 my $best_dpg=[ @{$dpg_base} ];
 my %best_counts;
 my %baseline_lifts;
 my $improved=0;
 my $baseline_worst=1e9;
 my $best_m_counts=0;
 my $best_first_lift=undef;
 eval {
  # Baseline BIND -> commit base DPG and exit cal mode. Pass 1 with
  # counts=0 reads each anchor on the BASE DPG (the corrected profile
  # with all-zero counts equals base), giving us the baseline lifts
  # for both the self-gate and the revert-if-worse comparison.
  $state->{"phase"}="postcal_shadow_bind";
  $state->{"current_name"}="HDR20 post-cal shadow BIND baseline";
  $state->{"message"}="Binding committed DPG (single socket, cal off) and reading anchors";
  $state->{"shadow_fix_progress"}={};
  my $trim_planned=$config->{"lg_autocal_hdr20_postcal_trim_enable"};
  $trim_planned=1 if(!defined($trim_planned) || $trim_planned eq "");
  shadow_fix_progress($state,stage=>"prepare",anchors=>[@anchor_ire],tol=>$tol+0,target_lift=>$target_lift+0,
   max_passes=>$max_passes+0,pass=>0,lifts=>{},steps_total=>($trim_planned+0 ? 3 : 2));
  write_state($state);
  my $tone_first=lc($config->{"lg_autocal_hdr20_postcal_method"}||"tone") ne "probe" ? 1 : 0;
  my ($bind_resp,$bound,$bind_msg)=$tone_first ? (undef,1,"") : $bind_dpg->($dpg_base);
  if(!$bound) {
   # Bind failed: record note; corrected stays at base; skip correction
   # but still re-establish below.
   $status->{"status"}="skipped";
   $status->{"note"}="baseline bind not real (".$bind_msg."); correction skipped";
   return 1;
  }
  my $settle_ms=$config->{"postcal_shadow_settle_ms"};
  $settle_ms=3500 if(!defined($settle_ms) || $settle_ms+0 < 100);
  $settle_ms=$settle_ms+0;

  if(lc($config->{"lg_autocal_hdr20_postcal_method"}||"tone") ne "probe") {
   my ($fixed,$fix)=hdr20_postcal_run_tone_fix(config=>$config,state=>$state,dpg=>$dpg_base,peak=>$peak,
    target_lift=>$target_lift,probe_step=>$step,bind=>$bind_dpg,settle_ms=>$settle_ms);
   $status->{"method"}="tone";
   $status->{"trim"}=$fix;
   $state->{"hdr20_postcal_trim"}=$fix;
   log_line("HDR10 tone mapping fix: ".$fix->{"status"}." after ".$fix->{"reads"}." readings"
    .(defined($fix->{"worst_after"}) ? sprintf(", worst grey %.1f%% -> %.1f%% off",100*$fix->{"worst_before"},100*$fix->{"worst_after"}) : "")
    .($fix->{"note"} ne "" ? " (".$fix->{"note"}.")" : ""));
   my %result=(within_tolerance=>"self_gated",converged=>"converged",best_effort=>"best_effort",reverted=>"reverted");
   if(my $result=$result{$fix->{"status"}}) {
    $status->{"status"}=$result;
    $status->{"passes"}=$fix->{"passes"}+1;
    $status->{"reverted"}=json_bool($result eq "reverted");
    $status->{"tolerance"}=$fix->{"tolerance"};
    $status->{"baseline_worst"}=$fix->{"worst_before"};
    $status->{"best_worst"}=$fix->{"worst_after"};
    $status->{"within_tolerance"}=json_bool($result eq "self_gated" || $result eq "converged");
    $status->{"lift_before"}=$fix->{"lifts_before"}{5};
    $status->{"lift_after"}=$fix->{"lifts_after"}{5};
    $status->{"note"}=$fix->{"note"};
    $corrected=$fixed;
    # Already smoothed, and measured that way: the end of the run saves it as it is.
    $config->{"hdr20_postcal_curve_measured"}=1 if($result eq "converged" || $result eq "best_effort");
    return 1;
   }
   # The older search measures where each grey sits on the curve. It starts
   # from the committed curve.
   $status->{"note"}="tone mapping fix ".$fix->{"status"}." (".$fix->{"note"}."), used the zone probe instead. ";
   delete $status->{"trim"};
   my (undef,$back,$back_msg)=$bind_dpg->($dpg_base);
   if(!$back) {
    $status->{"status"}="skipped";
    $status->{"note"}.="baseline bind not real (".$back_msg."); correction skipped";
    return 1;
   }
   shadow_fix_progress($state,method=>"probe",tols=>undef,stage=>"prepare",anchors=>[@anchor_ire],tol=>$tol+0,
    max_passes=>$max_passes+0,pass=>0,lifts=>{},steps_total=>($trim_planned+0 ? 3 : 2));
  }

  # --- Dynamic zone probe -----------------------------------------
  # Measured on the C1: the post-cal sampling index is NOT a constant
  # fraction of the expanded index, and the loop-state zone can differ
  # from the static table (an anchor placed off-zone eats counts with
  # no effect -- the dead-anchor symptom). Discover the zones on THIS
  # panel each run: bind the base with a deep prefix shelf ending at a
  # ladder of boundary indices placed between the prior zones, read the
  # anchors after each bind, and bracket each anchor's zone by the
  # FIRST shelf end that crushes it (zones are ordered by IRE, so one
  # ascending ladder serves all anchors; already-crushed anchors are
  # not re-read). Priors place the anchor within its bracket. An anchor
  # that never responds keeps its prior and is noted.
  if($zone_probe) {
   $state->{"phase"}="postcal_shadow_probe";
   $state->{"current_name"}="HDR20 post-cal shadow zone probe";
   $state->{"message"}="Probing the panel's post-cal DPG sampling zones";
   shadow_fix_progress($state,stage=>"probe",probe_step=>1,probe_steps=>scalar(@anchor_idx)+1,resolved=>[]);
   write_state($state);
   # Reference read per anchor on the bound base.
   my %probe_base_y;
   select(undef,undef,undef,$settle_ms/1000.0);
   for(my $ai=0; $ai<scalar(@anchor_steps); $ai++) {
    die "cancelled\n" if(cancelled());
    my ($reading,$error)=read_step($config,$anchor_steps[$ai],$state);
    die "cancelled\n" if(($error||"") eq "cancelled");
    next if($error || !$reading);
    my $xyz=reading_xyz($reading);
    my $y=(ref($xyz) eq "ARRAY") ? ($xyz->[1]+0) : 0;
    $probe_base_y{$ai}=$y if($y > 0);
   }
   # Ladder: boundaries between consecutive prior zones, plus one top
   # boundary past the last prior so the last anchor can be confirmed.
   my @ladder;
   for(my $ai=0; $ai<scalar(@anchor_idx)-1; $ai++) {
    push @ladder, int(($anchor_idx[$ai]+$anchor_idx[$ai+1])/2+0.5);
   }
   push @ladder, int($anchor_idx[-1]*1.35+0.5);
   my %resolved;   # anchor index in @anchor_ire -> first ladder X that crushed it
   my $probe_depth=300;
   my $lo_prev=13;
   my %bracket_lo;
   for(my $li=0; $li<scalar(@ladder); $li++) {
    my $X=$ladder[$li];
    my @todo=grep { !exists($resolved{$_}) && exists($probe_base_y{$_}) } (0..scalar(@anchor_steps)-1);
    last if(!scalar(@todo));
    shadow_fix_progress($state,probe_step=>$li+2,probe_steps=>scalar(@ladder)+1,
     resolved=>[map { $anchor_ire[$_]+0 } sort { $a <=> $b } keys %resolved]);
    die "cancelled\n" if(cancelled());
    my $shelf=hdr20_postcal_prefix_shelf($dpg_base,$X,$probe_depth);
    $shelf=hdr20_postcal_monotone_clamp($shelf) if($shelf);
    if(!$shelf) { last; }
    my ($p_resp,$p_bound,$p_msg)=$bind_dpg->($shelf);
    if(!$p_bound) {
     $status->{"note"}=($status->{"note"}||"")." zone probe X=$X bind not real (".$p_msg."); probe stopped; ";
     last;
    }
    select(undef,undef,undef,$settle_ms/1000.0);
    for my $ai (@todo) {
     my ($reading,$error)=read_step($config,$anchor_steps[$ai],$state);
     die "cancelled\n" if(($error||"") eq "cancelled");
     next if($error || !$reading);
     my $xyz=reading_xyz($reading);
     my $y=(ref($xyz) eq "ARRAY") ? ($xyz->[1]+0) : 0;
     # A shelf can crush a deep anchor below what the meter can read.
     # read_step only returns that zero after a passed meter health
     # check, so it is the strongest crush there is, not a failed read.
     # Skipping it left the anchor unresolved, and every later shelf
     # re-read it at about two minutes of zero re-reads each.
     next if($y <= 0 && !hdr20_postcal_probe_confirmed_zero($reading));
     if($y < 0.88*$probe_base_y{$ai}) {
      $resolved{$ai}=$X;
      $bracket_lo{$ai}=$lo_prev;
     }
    }
    $lo_prev=$X;
    shadow_fix_progress($state,resolved=>[map { $anchor_ire[$_]+0 } sort { $a <=> $b } keys %resolved]);
   }
   # Bracket refinement. One ladder shelf can crush two still-unresolved
   # anchors at once (the G3 put 10% and 15% in one bracket on 18 and 19
   # September 2026, which left them two indices apart where the
   # piecewise profile cannot steer them separately). Bisect every
   # shared bracket with a prefix shelf at its midpoint, re-reading only
   # the anchors in that bracket, until each anchor has its own bracket
   # or the bracket is 4 indices wide or narrower. The cap is global:
   # at most 3 refinement shelves per probe in total, so several shared
   # brackets cannot multiply the bind and low-light read cost.
   my %bracket_hi=%resolved;
   my %shared;
   for my $ai (keys %resolved) {
    push @{$shared{$bracket_lo{$ai}.":".$bracket_hi{$ai}}}, $ai;
   }
   my $refine_cap=3;
   my $refine_capped=0;
   my @refine_shelves;
   REFINE: for my $key (sort { (split(/:/,$a))[0] <=> (split(/:/,$b))[0] } keys %shared) {
    next if(scalar(@{$shared{$key}}) < 2);
    my ($g_lo,$g_hi)=split(/:/,$key);
    my @queue=([$g_lo+0,$g_hi+0,[ sort { $a <=> $b } @{$shared{$key}} ]]);
    while(scalar(@queue)) {
     my $group=shift @queue;
     my ($lo,$hi,$members)=@{$group};
     next if(scalar(@{$members}) < 2 || $hi-$lo <= 4);
     my $mid=int(($lo+$hi)/2);
     next if($mid <= $lo || $mid >= $hi || $mid < 14);
     if(scalar(@refine_shelves) >= $refine_cap) {
      $refine_capped=1;
      last REFINE;
     }
     die "cancelled\n" if(cancelled());
     my $shelf=hdr20_postcal_prefix_shelf($dpg_base,$mid,$probe_depth);
     $shelf=hdr20_postcal_monotone_clamp($shelf) if($shelf);
     next if(!$shelf); # this bracket keeps its ladder bracket; others may still refine
     my ($p_resp,$p_bound,$p_msg)=$bind_dpg->($shelf);
     if(!$p_bound) {
      $status->{"note"}=($status->{"note"}||"")." zone probe refinement X=$mid bind not real (".$p_msg."); refinement stopped; ";
      last REFINE;
     }
     push @refine_shelves, $mid;
     select(undef,undef,undef,$settle_ms/1000.0);
     my @below;
     my @above;
     for my $ai (@{$members}) {
      die "cancelled\n" if(cancelled());
      my ($reading,$error)=read_step($config,$anchor_steps[$ai],$state);
      die "cancelled\n" if(($error||"") eq "cancelled");
      next if($error || !$reading);
      my $xyz=reading_xyz($reading);
      my $y=(ref($xyz) eq "ARRAY") ? ($xyz->[1]+0) : 0;
      next if($y <= 0 && !hdr20_postcal_probe_confirmed_zero($reading));
      if($y < 0.88*$probe_base_y{$ai}) {
       $bracket_hi{$ai}=$mid;
       push @below, $ai;
      } else {
       $bracket_lo{$ai}=$mid;
       push @above, $ai;
      }
     }
     log_line("HDR20 post-cal shadow zone probe: refinement shelf X=$mid in bracket ".($lo+1)."..".$hi.": "
      .(scalar(@below) ? "IRE ".join("/",map { $anchor_ire[$_] } @below)." below" : "none below")
      .", ".(scalar(@above) ? "IRE ".join("/",map { $anchor_ire[$_] } @above)." above" : "none above"));
     push @queue, [$lo,$mid,\@below] if(scalar(@below) > 1);
     push @queue, [$mid,$hi,\@above] if(scalar(@above) > 1);
    }
   }
   if($refine_capped) {
    # Name the shared brackets the cap left unrefined (wider than 4
    # with more than one anchor); the lowest bracket was served first.
    my %left;
    for my $ai (keys %resolved) {
     push @{$left{$bracket_lo{$ai}.":".$bracket_hi{$ai}}}, $ai;
    }
    my @unrefined;
    for my $key (sort { (split(/:/,$a))[0] <=> (split(/:/,$b))[0] } keys %left) {
     next if(scalar(@{$left{$key}}) < 2);
     my ($lo,$hi)=split(/:/,$key);
     next if($hi-$lo <= 4);
     push @unrefined, ($lo+1)."..".$hi." (IRE ".join("/",map { $anchor_ire[$_] } sort { $a <=> $b } @{$left{$key}}).")";
    }
    log_line("HDR20 post-cal shadow zone probe: refinement cap of $refine_cap shelves reached; unrefined shared brackets: "
     .(scalar(@unrefined) ? join(", ",@unrefined) : "none"));
   }
   $state->{"postcal_shadow_zone_probe_refine"}=join(",",@refine_shelves);
   $state->{"postcal_shadow_zone_probe_refine_capped"}=$refine_capped ? json_true() : json_false();
   # Assign zones: clamp the prior into the measured bracket; keep the
   # prior when the anchor never responded. Anchors still sharing a
   # bracket are spread evenly through it (one third and two thirds for
   # a pair) instead of being clamped onto the same end. Consecutive
   # anchors keep at least 4 indices between them, moving the higher
   # IRE up, because closer anchors cannot be trimmed independently.
   my %share_count;
   my %share_rank;
   for(my $ai=0; $ai<scalar(@anchor_idx); $ai++) {
    next if(!exists($resolved{$ai}));
    my $key=$bracket_lo{$ai}.":".$bracket_hi{$ai};
    $share_rank{$ai}=$share_count{$key}||0;
    $share_count{$key}=$share_rank{$ai}+1;
   }
   my @probed_idx;
   my $probe_note="";
   for(my $ai=0; $ai<scalar(@anchor_idx); $ai++) {
    my $zone=$anchor_idx[$ai];
    if(exists($resolved{$ai})) {
     my $lo=(defined($bracket_lo{$ai}) ? $bracket_lo{$ai} : 13)+0;
     my $hi=$bracket_hi{$ai}+0;
     my $n=$share_count{$lo.":".$hi}||1;
     if($n > 1) {
      $zone=$lo+($hi-$lo)*($share_rank{$ai}+1)/($n+1);
      $zone=$lo+1 if($zone < $lo+1);
      $probe_note.=$anchor_ire[$ai]."% shared bracket ".($lo+1)."..".$hi." ";
     } else {
      $zone=$lo+1 if($zone < $lo+1);
      $zone=$hi if($zone > $hi);
     }
    } else {
     $probe_note.=$anchor_ire[$ai]."% unresolved(prior kept) ";
    }
    $zone=int($zone+0.5);
    if(scalar(@probed_idx) && $zone < $probed_idx[-1]+4) {
     my $spaced=$probed_idx[-1]+4;
     my $above="";
     if(exists($resolved{$ai}) && $spaced > $bracket_hi{$ai}+0) {
      $above=", above its measured bracket ".((defined($bracket_lo{$ai}) ? $bracket_lo{$ai} : 13)+1)."..".$bracket_hi{$ai};
     }
     log_line("HDR20 post-cal shadow zone probe: IRE ".$anchor_ire[$ai]." moved from $zone to $spaced to keep 4 indices above IRE ".$anchor_ire[$ai-1].$above);
     $zone=$spaced;
    }
    push @probed_idx, $zone;
    $state->{"postcal_shadow_zone_IRE_".$anchor_ire[$ai]}=$zone;
   }
   @anchor_idx=@probed_idx;
   log_line("HDR20 post-cal shadow zone probe: zones ".join("/",@anchor_idx)." for IRE ".join("/",@anchor_ire)
    .(scalar(@refine_shelves) ? " refinement shelves ".join("/",@refine_shelves) : "")
    .($refine_capped ? " (refinement cap reached)" : "")
    .($probe_note ne "" ? " (".$probe_note.")" : ""));
   $status->{"zone_probe"}=join(",",@anchor_idx);
   # No base re-bind needed here: pass 1 below binds the all-zero-counts
   # candidate, which IS the base.
  }
  # -----------------------------------------------------------------

  # Per-anchor counts hash: anchor index -> counts. Initialize to 0
  # (counts >= 0: pull-DOWN only, overshoot-to-dark self-corrects).
  my %counts;
  for my $idx (@anchor_idx) { $counts{$idx}=0; }
  # Previous pass's (counts, lift) per anchor -- the second point the
  # secant update needs from pass 2 onward.
  my %prev_counts;
  my %prev_lifts;
  # Anchors whose zone estimate proved wrong for this panel (big count
  # move, no lift response) -- frozen by the dead-anchor guard below.
  my %dead_anchor;
  # Pass-1 counts per anchor (the cumulative slope's first point) and
  # the per-anchor best pass so far (lift closest to the target) a
  # frozen anchor is parked at.
  my %first_counts;
  my %anchor_best_counts;
  my %anchor_best_err;
  # Hold-and-confirm state: an anchor whose secant was rejected after a
  # >=25-count move is held at the same counts for one pass and re-read;
  # hold_counts / hold_lifts keep the point before that move so the
  # fresh read gives the drift over it. confirm_streak counts the
  # confirm-driven updates since the last ordinary (secant, median or
  # gain) pass; after two the anchor degrades to the median slope, so
  # spillover from a neighbour cannot keep a dead anchor inflating
  # indefinitely.
  my %hold;
  my %hold_counts;
  my %hold_lifts;
  my %confirm_streak;
  # Curve bound by the last pass that read every anchor, and the
  # luminance it read per IRE: the mid-tone trim starts from these.
  my $last_pass_dpg;
  my %last_pass_y;

  for(my $pass=1; $pass<=$max_passes; $pass++) {
   die "cancelled\n" if(cancelled());

   # Build the corrected DPG from the current counts and clamp to
   # ascending-by-channel + pinned black. The apply_profile helper
   # handles the ramp/plateau/interp/ramp-out shape; monotone_clamp
   # keeps the array ascending per channel block.
   my @anchor_list;
   for my $idx (@anchor_idx) { push @anchor_list, [$idx,$counts{$idx}]; }
   my $profile=hdr20_postcal_apply_profile($dpg_base,\@anchor_list);
   my $candidate=hdr20_postcal_monotone_clamp($profile);
   # The 4-index spacing leaves about 128 counts of headroom between
   # neighbours on an identity-slope base; say so if the clamp still
   # had to move the profile at an anchor index.
   for(my $ai=0; $ai<scalar(@anchor_idx); $ai++) {
    my $idx=$anchor_idx[$ai];
    my @delta;
    for(my $channel=0;$channel<3;$channel++) {
     my $d=$candidate->[$channel*1024+$idx]-$profile->[$channel*1024+$idx];
     push @delta, $d if($d != 0);
    }
    if(scalar(@delta)) {
     log_line("HDR20 post-cal shadow correction pass $pass: monotone clamp raised anchor index $idx (IRE ".$anchor_ire[$ai].") by ".join("/",@delta)." counts");
    }
   }

   $state->{"phase"}="postcal_shadow";
   $state->{"current_name"}="HDR20 post-cal shadow correction pass $pass";
   $state->{"message"}="Re-committing DPG before reading shadow anchors (pass $pass)";
   shadow_fix_progress($state,stage=>"correct",pass=>$pass+0);
   write_state($state);
   my ($cand_resp,$cand_bound,$cand_msg)=$bind_dpg->($candidate);
   $state->{"postcal_shadow_pass_".$pass."_counts"}={ %counts };
   # Counts bound for this pass; the early exit below compares the
   # updated counts against them.
   my %pass_counts=%counts;
   if(!$cand_bound) {
    $status->{"note"}=($status->{"note"}||"")." pass $pass: bind not real (".$cand_msg."); ";
    last;
   }
   # Settle, then read each anchor.
   select(undef,undef,undef,$settle_ms/1000.0);
   my $worst=0;
   my %lift_for;
   my %pass_y;
   for(my $ai=0; $ai<scalar(@anchor_steps); $ai++) {
    my $astep=$anchor_steps[$ai];
    my $atarget=$anchor_targets[$ai];
    my ($reading,$error)=read_step($config,$astep,$state);
    if($error || !$reading) {
     # A cancelled read comes back as the string "cancelled", not a
     # die; raise it here (inside the eval, whose handler rethrows) so
     # the job ends cancelled instead of finalising a best effort.
     die "cancelled\n" if(($error||"") eq "cancelled" || cancelled());
     $status->{"note"}=($status->{"note"}||"")." pass $pass anchor ".$astep->{"ire"}."%: read failed (".($error||"no reading")."); ";
     last;
    }
    my $xyz=reading_xyz($reading);
    my $y=(ref($xyz) eq "ARRAY") ? ($xyz->[1]+0) : 0;
    # Single read per anchor (operator choice 2026-07-04): the
    # unconditional double-read predates the pattern-insertion port --
    # with insertion stabilizing the panel between reads the second
    # sample bought little, and the operator judged shadow detail
    # better without it. The revert-if-worse gate and best-pass
    # tracking still protect the committed result from a single noisy
    # read.
    my $lift=($atarget > 0) ? ($y/$atarget) : 0;
    $lift_for{$anchor_idx[$ai]}=$lift;
    $pass_y{$astep->{"ire"}}=$y;
    my $excess=abs($lift-$target_lift);
    $worst=$excess if($excess > $worst);
    $state->{"postcal_shadow_pass_".$pass."_IRE_".$astep->{"ire"}."_lift"}=$lift;
    my $progress=shadow_fix_progress($state);
    if(ref($progress) eq "HASH") {
     $progress->{"lifts"}={} if(ref($progress->{"lifts"}) ne "HASH");
     $progress->{"lifts"}->{$pass}={} if(ref($progress->{"lifts"}->{$pass}) ne "HASH");
     $progress->{"lifts"}->{$pass}->{$astep->{"ire"}}=sprintf("%.4f",$lift)+0;
    }
   }
   # If any anchor failed to read, the inner loop bailed with $worst
   # reflecting only the partial set; treat as a hard fail for this
   # pass and bail the outer loop below.
   # If the inner anchor loop bailed out (read failure), break the
   # outer pass loop too.
   if($status->{"note"} =~ / pass $pass anchor /) {
    last;
   }
   $status->{"passes"}=$pass;
   $state->{"postcal_shadow_pass_".$pass."_worst"}=$worst;
   $last_pass_dpg=$candidate;
   %last_pass_y=%pass_y;
   # Per-anchor best pass: the counts whose lift came closest to the
   # target. A frozen anchor is parked here rather than at its last
   # (possibly overshooting) value.
   foreach my $idx (@anchor_idx) {
    next if(!defined($lift_for{$idx}));
    my $err=abs($lift_for{$idx}-$target_lift);
    if(!defined($anchor_best_err{$idx}) || $err < $anchor_best_err{$idx}) {
     $anchor_best_err{$idx}=$err;
     $anchor_best_counts{$idx}=$counts{$idx};
    }
   }

   # Track pass-1 lifts for the lift_before status field (the 5%
   # anchor is representative of the lifted shadow region).
   if($pass == 1) {
    $baseline_worst=$worst;
    my $first_lift=$lift_for{$anchor_idx[0]};
    $status->{"lift_before"}=$first_lift if(defined($first_lift));
    foreach my $idx (@anchor_idx) {
     $baseline_lifts{$idx}=$lift_for{$idx} if(defined($lift_for{$idx}));
     $first_counts{$idx}=$counts{$idx};
    }
    # Self-gating: if pass 1 (counts=0 -> correction=base) is already
    # inside tol across all anchors, apply no correction. The 8-bit run
    # lands here; no further shadow reads.
    if($worst <= $tol) {
     $status->{"status"}="self_gated";
     $status->{"lift_after"}=$first_lift if(defined($first_lift));
     $status->{"m_counts"}=0;
     $status->{"baseline_worst"}=$worst;
     $status->{"best_worst"}=$worst;
     $status->{"within_tolerance"}=json_true();
     $status->{"note"}=($status->{"note"}||"")." baseline already within tol on all anchors; no correction needed.";
     # Leave the pass loop, not the subroutine. The common finaliser below
     # must still re-establish the held CAL session before the real 3D LUT and
     # tone map are committed.
     last;
    }
   }

   # Best-tracking: any pass whose worst is below the best so far wins.
   # Capture the 5%-anchor lift of the best pass so lift_after can be
   # reported accurately (single-anchor implementation had this for
   # free; per-anchor tracking has to remember explicitly).
   if($worst+0 < $best_worst+0) {
    $best_worst=$worst;
    $best_dpg=[ @{$candidate} ];
    %best_counts=%counts;
    $improved=1;
    $best_first_lift=$lift_for{$anchor_idx[0]};
   }

   # Converged across all anchors.
   if($worst <= $tol) {
    $status->{"status"}="converged";
    last;
   }

   # Update counts: pull-DOWN only (counts >= 0).
   # Pass 1 (baseline, counts all 0) has no slope information, so it
   # takes the coarse gain step: counts[idx] += gain * (lift-1).
   # Pass >= 2 solves a per-anchor SECANT from the last two
   # (counts, lift) points -- the measured sensitivity of THIS anchor
   # on THIS panel -- so refinement lands on target instead of
   # stair-stepping at a fixed gain that only matches one anchor's
   # true sensitivity. Rails:
   #  - a usable slope must be negative (more roll-down => less
   #    light); wrong-sign / near-flat slopes are read noise, not
   #    physics;
   #  - an anchor slope flatter than half the median of its peers is
   #    replaced by the median (adjacent anchors share the same DPG
   #    band; a 5x sensitivity cliff between neighbours is noise --
   #    seen at the 20% anchor on the C1);
   #  - the per-pass move is capped so one bad slope can't blow an
   #    anchor into deep overshoot;
   #  - a secant rejected after a >=25-count move is either one noisy
   #    read or a dead anchor: the anchor is held at the same counts for
   #    one pass and re-read, and the drift over the held move then
   #    either confirms a usable slope or parks the anchor at its best
   #    pass (the G3 froze a live 10% anchor on one noisy read, and the
   #    same anchor on the other job was flat over 197 counts).
   my %slope_for;
   my @valid_slopes;
   for my $idx (@anchor_idx) {
    next if(!defined($lift_for{$idx}) || !defined($prev_lifts{$idx}) || !defined($prev_counts{$idx}));
    my $dc=$counts{$idx}-$prev_counts{$idx};
    next if(abs($dc) < 1);
    my $s=($lift_for{$idx}-$prev_lifts{$idx})/$dc;
    next if($s >= -0.0002);
    $slope_for{$idx}=$s;
    push @valid_slopes, $s;
   }
   my $median_slope=undef;
   if(scalar(@valid_slopes)) {
    my @ss=sort { $a <=> $b } @valid_slopes;
    $median_slope=$ss[int(scalar(@ss)/2)];
   }
   # Cumulative slope per anchor from its pass-1 point: the reference a
   # confirm slope is judged against (median over the OTHER anchors
   # that have one), so a neighbour's spillover alone cannot pass as
   # the anchor's own response.
   my %cum_slope_for;
   for my $idx (@anchor_idx) {
    next if(!defined($lift_for{$idx}) || !defined($first_counts{$idx}) || !defined($baseline_lifts{$idx}));
    my $dc=$counts{$idx}-$first_counts{$idx};
    next if(abs($dc) < 1);
    my $s=($lift_for{$idx}-$baseline_lifts{$idx})/$dc;
    next if($s >= -0.0002);
    $cum_slope_for{$idx}=$s;
   }
   my %slope_src;
   for(my $ai=0; $ai<scalar(@anchor_idx); $ai++) {
    my $idx=$anchor_idx[$ai];
    my $lift=$lift_for{$idx};
    next if(!defined($lift));
    if(($dead_anchor{$idx}||0) >= 1) {
     $prev_counts{$idx}=$counts{$idx};
     $prev_lifts{$idx}=$lift;
     $slope_src{$idx}="dead";
     next;
    }
    my $own_slope=$slope_for{$idx};
    my $slope=undef;
    my $src="gain";
    if($hold{$idx}) {
     # Confirm pass: the anchor was held at the same counts after a
     # rejected secant, so this fresh read gives the drift over the
     # held move without the single read that rejected it. A drift
     # that is negative and at least 0.0002 in magnitude proves the
     # anchor alive; a flat or positive one means its zone estimate is
     # wrong for this panel: declare it dead and park it at the counts
     # of its best pass so far (lift closest to the target), not its
     # last value, so the frozen anchor leaves no bump in the DPG (the
     # first zone-table run pushed a dead 15% anchor to 101 counts
     # with zero effect).
     $hold{$idx}=0;
     my $dc=$counts{$idx}-$hold_counts{$idx};
     my $confirm=(abs($dc) >= 1) ? ($lift-$hold_lifts{$idx})/$dc : 0;
     my @peer_cum=map { $cum_slope_for{$_} } grep { $_ != $idx && defined($cum_slope_for{$_}) } @anchor_idx;
     my $peer_median=undef;
     if(scalar(@peer_cum)) {
      my @ss=sort { $a <=> $b } @peer_cum;
      $peer_median=$ss[int(scalar(@ss)/2)];
     }
     if($confirm > -0.0002) {
      # Flat or positive drift over a held move: the anchor is dead.
      $dead_anchor{$idx}=1;
      $state->{"postcal_shadow_dead_anchor_".$idx}=json_true();
      $prev_counts{$idx}=$counts{$idx};
      $prev_lifts{$idx}=$lift;
      $counts{$idx}=defined($anchor_best_counts{$idx}) ? $anchor_best_counts{$idx}+0 : $counts{$idx};
      $slope_src{$idx}="dead";
      next;
     }
     # A live drift weaker than half the peers' cumulative median is
     # treated like a flat secant on the ordinary path: the median
     # slope drives the update instead (the anchor is slow, not dead).
     my $weak=(defined($peer_median) && abs($confirm) < 0.5*abs($peer_median)) ? 1 : 0;
     if(($confirm_streak{$idx}||0) >= 2) {
      # Two confirm-driven updates without an ordinary pass between
      # them: the anchor is live, but its own slope is not trusted any
      # further. Degrade to the median-slope update, or sit this pass
      # out when no peer has one; never declare it dead here. Waiting
      # keeps the streak so the hold/confirm cycle does not restart.
      if(defined($median_slope)) {
       $slope=$median_slope;
       $src="median";
      } else {
       $prev_counts{$idx}=$counts{$idx};
       $prev_lifts{$idx}=$lift;
       $slope_src{$idx}="wait";
       next;
      }
     } elsif($weak && defined($median_slope)) {
      $slope=$median_slope;
      $src="median";
     } else {
      $slope=$confirm;
      $src="confirmed";
      $confirm_streak{$idx}=($confirm_streak{$idx}||0)+1;
     }
    } elsif(defined($own_slope)) {
     $slope=$own_slope;
     $src="secant";
     if(defined($median_slope) && abs($slope) < 0.5*abs($median_slope)) {
      $slope=$median_slope;
      $src="median";
     }
    } elsif(defined($prev_counts{$idx}) && defined($prev_lifts{$idx})
            && abs($counts{$idx}-$prev_counts{$idx}) >= 25) {
     # Rejected secant after a big move: one noisy read or a dead
     # anchor. Hold the counts for one pass and re-read instead of
     # inflating the anchor on a substituted slope; the next pass
     # confirms the slope or parks the anchor.
     $hold{$idx}=1;
     $hold_counts{$idx}=$prev_counts{$idx};
     $hold_lifts{$idx}=$prev_lifts{$idx};
     $prev_counts{$idx}=$counts{$idx};
     $prev_lifts{$idx}=$lift;
     $slope_src{$idx}="hold";
     next;
    } elsif(defined($median_slope)) {
     $slope=$median_slope;
     $src="median";
    }
    $slope_src{$idx}=$src;
    # Any ordinary update (secant, median or gain) ends a confirm
    # streak; only a hold carries it into the next confirm.
    $confirm_streak{$idx}=0 if($src ne "confirmed");
    my $next;
    if(defined($slope)) {
     $next=$counts{$idx} + ($target_lift-$lift)/$slope;
    } elsif($pass == 1 && $ai == 0 && $seed_apply && $M > 0 && $lift > $target_lift) {
     # First correction of a lifted 5% anchor: start from the seed
     # (last converged count for this TV and picture mode, or the
     # configured value) instead of the coarse gain step, but never
     # more than the gain step plus the 60-count move cap, so a stale
     # seed cannot be bound uncapped.
     my $gain_step=$counts{$idx} + $gain*($lift-$target_lift);
     my $seed_cap=$gain_step+60;
     $next=($M > $seed_cap) ? $seed_cap : $M;
     $slope_src{$idx}="seed";
     log_line("HDR20 post-cal shadow correction: 5% anchor seeded at ".sprintf("%.1f",$next)." counts from the ".$seed_src
      .(($M > $seed_cap) ? " (seed ".int($M+0.5)." clamped to the gain step plus 60)" : "")
      ." (picture mode '".($config->{"picture_mode"}||"")."')");
    } else {
     $next=$counts{$idx} + $gain*($lift-$target_lift);
     if($pass == 1 && $ai == 0 && $M > 0) {
      if($seed_apply) {
       log_line("HDR20 post-cal shadow correction: seed not applied: pass-1 lift ".sprintf("%.3f",$lift)." is not above target ".sprintf("%.3f",$target_lift)."; 5% anchor takes the floored gain step");
      } else {
       log_line("HDR20 post-cal shadow correction: matrix seed not applied: ".$seed_why."; 5% anchor takes the gain step");
      }
     }
    }
    # Cap the secant move per pass; the pass-1 gain step stays uncapped
    # (it is the coarse jump and $slope is never defined on pass 1).
    if(defined($slope)) {
     my $max_move=60;
     $next=$counts{$idx}+$max_move if($next > $counts{$idx}+$max_move);
     $next=$counts{$idx}-$max_move if($next < $counts{$idx}-$max_move);
    }
    $next=0 if($next < 0);
    $prev_counts{$idx}=$counts{$idx};
    $prev_lifts{$idx}=$lift;
    $counts{$idx}=$next+0;
   }
   $state->{"postcal_shadow_pass_".$pass."_slope_src"}={ %slope_src };
   $state->{"postcal_shadow_pass_".$pass."_confirm_streak"}={ %confirm_streak };
   # Early exit: when no anchor's counts changed by a whole count
   # (every anchor frozen, floored or converged) another pass would
   # only cost a bind and six low-light reads for the same result.
   my $moved=0;
   for my $idx (@anchor_idx) {
    $moved=1 if(abs($counts{$idx}-$pass_counts{$idx}) >= 1);
    $moved=1 if($hold{$idx}); # a held anchor still needs its confirm read
   }
   if(!$moved) {
    $status->{"note"}=($status->{"note"}||"")." early exit after pass $pass: no anchor counts changed; ";
    log_line("HDR20 post-cal shadow correction: no anchor counts changed after pass $pass; stopping early");
    last;
   }
  }

  # best-tracking fallback: if no pass beat large (e.g. all reads
  # failed), best_dpg stays at base. The lift_after / m_counts fields
  # are populated from best_counts if any pass ran.
  my $best_5=$best_counts{$anchor_idx[0]};
  $best_m_counts=int(($best_5+0)+0.5) if(defined($best_5));
  # lift_after: the 5%-anchor lift of the best pass (or the baseline
  # 5% lift if no pass improved on the baseline).
  if(defined($best_first_lift)) {
   $status->{"lift_after"}=$best_first_lift;
  } elsif(defined($baseline_lifts{$anchor_idx[0]})) {
   $status->{"lift_after"}=$baseline_lifts{$anchor_idx[0]};
  }
  $status->{"m_counts"}=$best_m_counts;
  $status->{"baseline_worst"}=$baseline_worst if($baseline_worst < 1e8);
  $status->{"best_worst"}=$best_worst if($best_worst < 1e8);
  $status->{"within_tolerance"}=json_bool($best_worst < 1e8 && $best_worst <= $tol);

  # Revert-if-worse: if no pass's worst beat the baseline worst
  # (pass-1 worst), keep corrected=base. The panel is already on base
  # DPG from the baseline BIND, so no rollback is needed.
  if(($status->{"status"}||"") eq "self_gated") {
   $corrected=[ @{$dpg_base} ];
  } elsif(!$improved || $best_worst+0 >= $baseline_worst+0) {
   $status->{"reverted"}=json_true();
   $status->{"status"}="reverted" if(($status->{"status"}||"") ne "converged");
   $status->{"note"}=($status->{"note"}||"")."best pass worst (".sprintf("%.3f",$best_worst).") did not improve on baseline (".sprintf("%.3f",$baseline_worst)."); corrected=base DPG.";
   $corrected=[ @{$dpg_base} ];
  } else {
   # Apply best_counts to compute final corrected DPG and persist the
   # 5% anchor's count as the matrix seed for next time.
   my @best_anchor_list;
   for my $idx (@anchor_idx) { push @best_anchor_list, [$idx,$best_counts{$idx}]; }
   $corrected=hdr20_postcal_apply_profile($dpg_base,\@best_anchor_list);
   $corrected=hdr20_postcal_monotone_clamp($corrected);
   my $best_status=hdr20_postcal_best_status($improved,$best_worst,$baseline_worst,$tol);
   $status->{"status"}=$best_status;
   # Persist the 5% count as next time's seed only when this run
   # converged; a best-effort count is not a trustworthy start.
   my $seed=$best_counts{$anchor_idx[0]};
   if(defined($seed) && $seed+0 > 0 && $best_status eq "converged") {
    my $saved=hdr20_postcal_save_matrix($matrix_path,$lg_generation,$model_str,$seed,$band_top_ire,$taper_top_ire,$config->{"picture_mode"}||"");
    $state->{"postcal_shadow_matrix_saved"}=$saved ? json_true() : json_false();
   }
   if($best_status eq "converged") {
    $status->{"note"}=($status->{"note"}||"")."converged within tolerance (worst ".sprintf("%.3f",$best_worst).", tolerance ".sprintf("%.3f",$tol).", baseline ".sprintf("%.3f",$baseline_worst).").";
   } else {
    $status->{"note"}=($status->{"note"}||"")."best effort improved the worst anchor to ".sprintf("%.3f",$best_worst)." from ".sprintf("%.3f",$baseline_worst).", but did not meet the ".sprintf("%.3f",$tol)." tolerance.";
   }
  }
  # Mid-tone trim, on whatever curve the shadow correction settled on.
  # Skipped when a bind or a read already failed in this stage: the
  # panel is then not in a state worth measuring further.
  if(!cancelled() && ($status->{"passes"}||0) >= 1
   && ($status->{"note"}||"") !~ /bind not real|read failed/) {
   my ($trimmed,$trim)=hdr20_postcal_run_trim(
    config=>$config,state=>$state,dpg=>$corrected,peak=>$peak,target_lift=>$target_lift,
    probe_step=>$step,bind=>$bind_dpg,settle_ms=>$settle_ms,
    bound_dpg=>$last_pass_dpg,bound_y=>{ %last_pass_y });
   $status->{"trim"}=$trim;
   $state->{"hdr20_postcal_trim"}=$trim;
   if(ref($trimmed) eq "ARRAY" && scalar(@{$trimmed}) == 3072 && ref($trim) eq "HASH"
    && (($trim->{"status"}||"") eq "converged" || ($trim->{"status"}||"") eq "best_effort")) {
    $corrected=$trimmed;
    $status->{"note"}=($status->{"note"}||"")." mid-tone trim: worst ".sprintf("%.3f",$trim->{"worst_before"}||0)
     ." -> ".sprintf("%.3f",$trim->{"worst_after"}||0)." over ".join("/",@{$trim->{"anchors"}||[]})."%.";
   }
  }
  1;
 } or do {
  my $inner_err=$@ || "HDR20 post-cal shadow inner eval failed";
  $inner_err=~s/[\r\n]+/ /g;
  # Let cancellation propagate in its canonical form: the substitution
  # above turned "cancelled\n" into "cancelled ", and the outer handlers
  # match the bare word.
  die "cancelled\n" if($inner_err =~ /^cancelled\s*$/i);
  # Any non-cancellation error: corrected stays at base DPG, record note,
  # still re-establish below.
  $status->{"status"}="error" if(($status->{"status"}||"") ne "skipped" && ($status->{"status"}||"") ne "self_gated" && ($status->{"status"}||"") ne "converged" && ($status->{"status"}||"") ne "best_effort" && ($status->{"status"}||"") ne "reverted");
  $status->{"note"}=($status->{"note"}||"")."inner eval error: ".$inner_err."; corrected=base DPG.";
 };

 # Store $corrected back into config so the final 3D commit (3D LUT +
 # tone map upload) carries it. The panel-side BIND happens later, in
 # the held session the re-establish just staged.
 $config->{"full_workflow_dpg_data"}=$corrected;
 $config->{"hdr20_1d_dpg_data"}=$corrected;
 $state->{"hdr20_postcal_shadow_dpg_data"}=$corrected;

 # ALWAYS RE-ESTABLISH the held cal session before returning. The
 # sub BROKE the held session at the baseline BIND; without this, the
 # 3D worker would try to profile / upload against a stale session.
 my $re_ok=$reestablish->($corrected);
 $status->{"reestablished"}=$re_ok ? json_true() : json_false();
 if(!$re_ok) {
  $status->{"note"}=($status->{"note"}||"")."re-establish reported failure; 3D profiling will likely fail.";
 }
 $state->{"hdr20_postcal_shadow"}=$status;
 shadow_fix_progress($state,stage=>"finish");
 return $status;
}

unless(caller()) {
my $config=decode_json_safe(read_file($config_file),{});
autocal3d_set_target_white($config);
$LG_3D_REQUEST_CONTEXT=$config;
$LG_3D_AUTOMATION_TOKEN=$config->{automation_token}
 if(ref($config) eq "HASH" && defined($config->{automation_token})
    && $config->{automation_token}=~/^[A-Za-z0-9_.:-]{8,200}$/);
# Calibration-card Target White / Target Black overrides flow into the
# fixture-mode synthetic readings and the profile target curve.
if(ref($config) eq "HASH") {
 if(defined($config->{"target_white_luminance"}) && !$config->{"target_white_use_measured"} && ($config->{"target_white_luminance"}+0) > 0) {
  $config->{"fixture_white_y"} = $config->{"target_white_luminance"}+0;
 }
 if(defined($config->{"target_black_luminance"}) && !$config->{"target_black_use_measured"} && ($config->{"target_black_luminance"}+0) >= 0) {
  $config->{"fixture_black_y"} = $config->{"target_black_luminance"}+0;
 }
}
unlink($stop_file);
# Standalone Tone Mapping Shadow Fix (Tone Map tab). The server put the saved
# 3D LUT, tone curve and peak for this picture mode into the config. The run
# is the imported-LUT commit of a full workflow followed by the shadow fix:
# reload the saved LUT and tone map so the TV is in a known state, measure and
# trim, then commit the LUT and the corrected tone map again. It is not a Full
# Auto Cal run, so the status never carries full_workflow.
my $shadow_fix_only=(ref($config) eq "HASH" && $config->{"shadow_fix_only"}) ? 1 : 0;
# Dolby Vision has neither a 3D LUT nor a tone map to reload.
exit run_dv_shadow_fix($config) if($shadow_fix_only && lc($config->{"signal_mode"}||$config->{"requested_signal_mode"}||"") eq "dv");
# Fine tune of a saved 3D LUT (Calibration History). The server put the saved
# files into the config. The run loads that LUT, measures it and corrects it.
my $fine_tune_only=(ref($config) eq "HASH" && $config->{"fine_tune_only"} && !$shadow_fix_only) ? 1 : 0;
if($fine_tune_only) {
 $config->{"method"}="imported";
 $config->{"upload"}=json_true();
 $config->{"output"}="upload";
 $config->{"post_check"}=json_false();
 delete $config->{$_} foreach(qw(full_workflow full_workflow_dpg_data hdr20_1d_dpg_data));
}
if($shadow_fix_only) {
 $config->{"method"}="imported";
 $config->{"upload"}=json_true();
 $config->{"output"}="upload";
 $config->{"post_check"}=json_false();
 $config->{"full_workflow"}=json_true();
 $config->{"lg_autocal_hdr20_postcal_shadow_enable"}=1;
 delete $config->{"solve_only"};
 delete $config->{"fixture_mode"};
 delete $config->{"full_autocal_run_id"};
}
my $method=lc($config->{"method"}||"matrix");
$method="matrix" unless($method eq "matrix" || $method eq "ramp" || $method eq "lattice"
 || $method eq "skeleton" || $method eq "hybrid" || $method eq "imported");
# Volume profiling needs the client-expanded node list (except skeleton, which
# can expand server-side). Without patches, fall back to 5-point matrix.
# solve_only re-solves from lattice_readings and must KEEP method=hybrid so
# residual defaults stay sparse-volume strength (do not demote to matrix).
if(!$config->{"solve_only"}
 && ($method eq "lattice" || $method eq "hybrid")
 && (ref($config->{"lattice_patches"}) ne "ARRAY" || !@{$config->{"lattice_patches"}})) {
 $method="matrix";
}
my ($signal_mode,$signal_mode_error)=sanitize_signal_mode($config->{"requested_signal_mode"},$config->{"ui_signal_mode"},$config->{"signal_mode"});
$config->{"signal_mode"}=$signal_mode;
# HDR10 always starts from the five matrix readings (imported upload OK).
# Also demote solve_only hybrid/lattice so standalone HDR solves stay matrix.
if($signal_mode eq "hdr10" && $method ne "matrix" && $method ne "imported") {
 log_line("HDR10 forces method=matrix (was $method)");
 $method="matrix";
 $config->{"solve_matrix_only"}=1 if($config->{"solve_only"});
}
$config->{"method"}=$method;
$config->{"target_gamut"}=sanitize_target_gamut($config->{"target_gamut"},$signal_mode);
$config->{"target_gamma"}=sanitize_target_gamma($config->{"target_gamma"},$signal_mode);
my $run_model_target_gamma=$config->{"solve_only"}
 ? $config->{"target_gamma"}
 : dpg_calibration_gamma($config,$signal_mode,$config->{"target_gamma"});
my $run_target_context=autocal3d_target_context_for(
 $run_model_target_gamma,$signal_mode);
die "Unable to resolve 3D calibration target context\n"
 if(ref($run_target_context) ne "HASH");
$config->{"calibration_target_context"}={%{$run_target_context}};
# Quant range: 1=Limited, 2=Full. Prefer explicit body fields; never silently
# invent limited when the start path already aligned to conf. Empty still
# defaults to limited only as a last-resort legacy fallback (pre-fix callers).
sub _normalize_signal_range_field {
 my ($v)=@_;
 return "" if(!defined($v));
 $v="$v";
 return $v if($v eq "1" || $v eq "2");
 return "1" if(lc($v) eq "limited" || lc($v) eq "legal");
 return "2" if(lc($v) eq "full");
 return "";
}
{
 my $sr=_normalize_signal_range_field($config->{"signal_range"});
 my $psr=_normalize_signal_range_field($config->{"pattern_signal_range"});
 my $tsr=_normalize_signal_range_field($config->{"transport_signal_range"});
 # Prefer transport (HDMI out) then pattern then signal; last resort limited.
 my $eff=$tsr || $psr || $sr || "1";
 $config->{"signal_range"}=$eff;
 $config->{"pattern_signal_range"}=$eff;
 $config->{"transport_signal_range"}=$eff;
 log_line("LG 3D LUT AutoCal quant range: signal_range=$eff (1=Limited 2=Full) method=$method signal_mode=".($config->{"signal_mode"}||""));
}
# Solve-only mode (generic measure -> solve -> export path): no meter, no TV,
# no upload -- build the model from POSTed lattice readings, generate + export
# the LUT, write the state file and exit. Uses its own state/stop paths so it
# can never collide with a real AutoCal run's UI state.
if($config->{"solve_only"}) {
 eval { run_solve_only($config); };
 if($@) {
  my $err=$@; $err =~ s/\s+$//;
  write_state({ status=>"error", solve_only=>json_true(), message=>"LUT solve failed: $err" });
  exit 1;
 }
 exit 0;
}

my @steps=($method eq "matrix") ? build_matrix_steps($config)
 : ($method eq "lattice") ? build_lattice_steps($config)
 : ($method eq "skeleton") ? build_skeleton_steps($config)
 : ($method eq "hybrid") ? build_hybrid_steps($config)
 : ($method eq "imported") ? ()
 : build_ramp_steps($config);
my $started_at=int(time()*1000);
my $retry_upload_only=$config->{"retry_upload_only"} ? 1 : 0;
my $prior_state=$retry_upload_only ? decode_json_safe(read_file($state_file),{}) : {};
my $state_method=$retry_upload_only ? lc($config->{"retry_parent_method"}||$prior_state->{"method"}||"imported") : $method;
my $profile_patch_count=($method eq "ramp") ? 65
 : (is_volume_profile_method($method) ? scalar(@steps)
 : ($method eq "imported" ? 0 : 5));

my $state={
 ($retry_upload_only && ref($prior_state) eq "HASH" ? %{$prior_state} : ()),
 status => "running",
 autocal3d => json_true(),
 started_at => ($retry_upload_only && ($prior_state->{"started_at"}||0) > 0 ? $prior_state->{"started_at"}+0 : $started_at),
 method => $state_method,
 current_step => 0,
 total_steps => ($retry_upload_only ? 1 : scalar(@steps)),
 profile_patch_count => ($retry_upload_only ? ($prior_state->{"profile_patch_count"}||0) : $profile_patch_count),
 current_name => ($retry_upload_only ? "Retrying LG 3D LUT upload..." : ($shadow_fix_only ? "Preparing Tone Mapping Shadow Fix..." : ($fine_tune_only ? "Preparing 3D LUT fine tune..." : "Preparing LG 3D LUT Auto Cal..."))),
 message => ($retry_upload_only ? "Reusing the exact generated payload; no measurements will be repeated" : ($shadow_fix_only ? "Reloading the saved 3D LUT and tone map" : ($fine_tune_only ? "Loading the saved 3D LUT on the TV" : "Starting"))),
 readings => ($retry_upload_only && ref($prior_state->{"readings"}) eq "ARRAY" ? $prior_state->{"readings"} : []),
 steps => ($retry_upload_only && ref($prior_state->{"steps"}) eq "ARRAY" ? $prior_state->{"steps"} : \@steps),
 signal_mode => $config->{"signal_mode"},
 fine_tune_after => json_bool($config->{"fine_tune_after"}),
 fine_tune_thorough => json_bool($config->{"fine_tune_thorough"}),
 target_gamut => $config->{"target_gamut"},
 target_gamma => $config->{"target_gamma"},
 calibration_target_context => {%{$run_target_context}},
 observer => (($config->{"observer"}||"") =~ /^(?:1931_2|1964_10|2015_2|2015_10)$/ ? $config->{"observer"} : "1931_2"),
};
if($retry_upload_only) {
 $state->{"retry_upload_only"}=json_true();
 $state->{"retry_started_at"}=$started_at;
 $state->{"retry_attempt_number"}=($prior_state->{"retry_attempt_number"}||0)+1;
 $state->{"upload_retry_available"}=json_false();
 delete $state->{"completed_at"};
 delete $state->{"elapsed_ms"};
 delete $state->{"terminal_commit_verified"};
}
delete $state->{automation_processing_epoch}; # A new worker must obtain fresh evidence.
$state->{"fine_tune"}={ standalone=>json_true(), stage=>"load", round=>0, source=>$config->{"fine_tune_source"}||"" } if($fine_tune_only);
if($shadow_fix_only) {
 $state->{"shadow_fix_only"}=json_true();
 delete $state->{"hdr20_postcal_shadow"};
 delete $state->{"hdr20_postcal_trim"};
 $state->{"shadow_fix_progress"}={ standalone=>json_true(),stage=>"prepare" };
}
if($config->{"full_workflow"} && !$shadow_fix_only) {
 $state->{"full_workflow"}=json_true();
 $state->{"full_autocal_run_id"}=$config->{"full_autocal_run_id"} if(defined($config->{"full_autocal_run_id"}) && $config->{"full_autocal_run_id"} ne "");
 $state->{"full_autocal_phase"}=$config->{"full_autocal_phase"} if(defined($config->{"full_autocal_phase"}) && $config->{"full_autocal_phase"} ne "");
 $state->{"full_autocal_post_commit_polish"}=json_bool($config->{"full_autocal_post_commit_polish"}) if(exists($config->{"full_autocal_post_commit_polish"}));
 $state->{"full_autocal_magic_wand"}=json_bool($config->{"full_autocal_magic_wand"}) if(exists($config->{"full_autocal_magic_wand"}));
}
write_state($state);
my $upload_requested=upload_requested($config);

eval {
 die "$signal_mode_error\n" if($signal_mode_error);
 if($shadow_fix_only) {
  die "Tone Mapping Shadow Fix needs HDR10 output\n" if(lc($config->{"signal_mode"}||"") ne "hdr10");
  die "Tone Mapping Shadow Fix needs the saved tone curve for this picture mode\n"
   if(ref($config->{"full_workflow_dpg_data"}) ne "ARRAY" || scalar(@{$config->{"full_workflow_dpg_data"}}) != 3072);
  die "Tone Mapping Shadow Fix needs a measured peak luminance\n"
   if(!defined($config->{"full_workflow_peak_luminance"}) || $config->{"full_workflow_peak_luminance"}+0 <= 0);
 }
 die "LG 3D LUT Auto Cal HDR10 is matrix-only (Calman parity)\n"
  if($config->{"signal_mode"} eq "hdr10" && $method ne "matrix" && $method ne "imported");
 # HDR20 post-cal shadow correction was MOVED to after the 3D LUT +
 # tone-map commit (operator-approved reorder, 2026-07-03). Running it
 # here (before profiling) made the trim converge against a mid-workflow
 # state -- identity 3D container, unstabilized panel -- and the
 # committed result then charted +4-10% off with residual chroma error.
 # The order test (base DPG -> 3D cal -> shadow after -> re-commit)
 # verified within +-2% luminance and dxy <= 0.0016 at 15-35% on the C1.
 # Profiling now always sees the greyscale stage's converged base DPG.
 # Imported upload skips the pre-profile unity reset: there is no profiling
 # to protect and the upload itself replaces whatever cube is loaded.
 my $unity_reset=($method eq "imported") ? undef : reset_3d_lut_to_unity_before_profile($config,$state);
 my @profile_readings;
 # Volume multi-anchor WRGB drift: re-sample W/R/G/B periodically and map every
 # profile XYZ back to the first-anchor epoch before residual/matrix solve.
 my $volume_drift_on=is_volume_profile_method($method) && !$config->{"fixture_mode"}
  && !(defined($config->{"volume_drift_disable"}) && ($config->{"volume_drift_disable"}+0));
 my $drift_interval_s=(defined($config->{"drift_interval_s"}) && ($config->{"drift_interval_s"}+0) > 0)
  ? ($config->{"drift_interval_s"}+0) : 180;
 my $drift_interval_patches=(defined($config->{"drift_interval_patches"}) && ($config->{"drift_interval_patches"}+0) > 0)
  ? int($config->{"drift_interval_patches"}+0) : 40;
 my @volume_drift_anchors;
 my $last_anchor_t=0;
 my $last_anchor_i=-9999;
 my $volume_black=[0,0,0];

 my $take_volume_anchor=sub {
  my ($label,$step_index)=@_;
  return unless($volume_drift_on);
  eval {
   my $a=capture_volume_drift_anchor($config,$state,$volume_black,$label,
    @volume_drift_anchors ? $volume_drift_anchors[$#volume_drift_anchors] : undef);
   push @volume_drift_anchors,$a;
   $config->{"low_light_expected_white_y"}=$a->{"white_y"}+0
    if(defined($a->{"white_y"}) && ($a->{"white_y"}+0) > 0);
   $last_anchor_t=$a->{"time"}||time();
   $last_anchor_i=defined($step_index) ? $step_index : $last_anchor_i;
   log_line(sprintf("volume drift anchor #%d %s white_y=%.3f",
    scalar(@volume_drift_anchors),$label||"",$a->{"white_y"}||0));
  };
  if($@) {
   my $err=$@; $err=~s/\s+$//;
   log_line("volume drift anchor failed ($label): $err");
   # A cancel stops the run. So does an anchor whose reads never agree: the
   # meter cannot be trusted at that point and the LUT would be built on it.
   die "$err\n" if($err =~ /cancelled|Drift anchor unstable/i);
  }
 };

 # Seed black from a pure black profile step if present (for primary subtract).
 foreach my $s (@steps) {
  if(($s->{"kind"}||"") eq "black") {
   # will refresh after first black read in the loop
   last;
  }
 }

 my %lut_build_read;
 lut_build_points($state,\@steps,\&lut_build_signal,\%lut_build_read) if(@steps);
 if($volume_drift_on && @steps) {
  $take_volume_anchor->("start",-1);
 }

 for(my $i=0;$i<@steps;$i++) {
  die "cancelled\n" if(cancelled());
  my $step=$steps[$i];
  lut_build_points($state,\@steps,\&lut_build_signal,\%lut_build_read,$step->{"name"});
  # The unity reset set phase=unity_reset; without this the UI's summary
  # line keeps saying "unity reset" for the entire profiling read.
  $state->{"phase"}="profile";
  $state->{"current_step"}=$i+1;
  $state->{"current_name"}=$step->{"name"};
  my $profile_total=scalar(@steps);
  $state->{"profile_current"}=$i+1;
  $state->{"profile_total"}=$profile_total;
  $state->{"message"}=($method eq "matrix" ? "Matrix profile " : "3D LUT profile ").($i+1)."/".$profile_total." - Reading ".($step->{"name"}||"patch");
  write_state($state);
  my ($reading,$error)=read_step($config,$step,$state);
  die "$error\n" if($error);
  my $measured_xyz=reading_xyz($reading);
  if(ref($measured_xyz) eq "ARRAY" && ($step->{"kind"}||"") eq "white" && ($step->{"level"}||0)+0 >= 99.9 && ($measured_xyz->[1]||0) > 0) {
   $config->{"low_light_expected_white_y"}=$measured_xyz->[1]+0;
  }
  if(ref($measured_xyz) eq "ARRAY" && ($step->{"kind"}||"") eq "black" && ($measured_xyz->[1]||0) >= 0) {
   $config->{"low_light_expected_black_y"}=$measured_xyz->[1]+0;
  }
  my $entry={ step=>$step, reading=>$reading, read_time=>time() };
  push @profile_readings,$entry if(($step->{"phase"}||"") ne "post_check");
  $lut_build_read{$step->{"name"}}=undef;
  lut_build_points($state,\@steps,\&lut_build_signal,\%lut_build_read);
  push @{$state->{"readings"}},{ %{$reading}, name=>$step->{"name"}, phase=>$step->{"phase"}, kind=>$step->{"kind"}, level=>$step->{"level"} };
  # Refresh black reference once we measure a black patch.
  if(($step->{"kind"}||"") eq "black") {
   my $bx=reading_xyz($reading);
   $volume_black=$bx if($bx);
  }
  write_state($state);

  if($volume_drift_on) {
   my $need=0;
   $need=1 if((time()-$last_anchor_t) >= $drift_interval_s);
   $need=1 if(($i-$last_anchor_i) >= $drift_interval_patches);
   $take_volume_anchor->("mid",$i) if($need && $i < $#steps);
  }
 }

 die "cancelled\n" if(cancelled());

 if($volume_drift_on) {
  $take_volume_anchor->("end",scalar(@steps));
  # Prefer black from measured black step for subtract; fall back to first anchor white floor.
  if(($volume_black->[0]+$volume_black->[1]+$volume_black->[2]) <= 0) {
   foreach my $e (@profile_readings) {
    next unless(ref($e->{"step"}) eq "HASH" && ($e->{"step"}{"kind"}||"") eq "black");
    my $bx=reading_xyz($e->{"reading"});
    if($bx){ $volume_black=$bx; last; }
   }
  }
  # Re-black-subtract primaries if first anchors used [0,0,0] before black was known.
  # Anchors store already-subtracted columns; if black was zero initially, leave as-is
  # (black is usually ~0 on OLED). Apply correction to all profile XYZ.
  my $rep=apply_volume_drift_to_profile_readings(\@profile_readings,$volume_black,\@volume_drift_anchors);
  my $a0=$volume_drift_anchors[0];
  my $aN=$volume_drift_anchors[$#volume_drift_anchors];
  my $sy=($a0 && $a0->{"white_y"}) ? $a0->{"white_y"} : 0;
  my $ey=($aN && $aN->{"white_y"}) ? $aN->{"white_y"} : 0;
  my $drift_summary={
   enabled => ($rep->{"corrected"} > 0 && $rep->{"anchors"} >= 2) ? 1 : 0,
   anchors => $rep->{"anchors"}+0,
   readings_corrected => $rep->{"corrected"}+0,
   interval_s => $drift_interval_s,
   interval_patches => $drift_interval_patches,
   start_y => $sy,
   end_y => $ey,
   dy_pct => ($sy > 0) ? (($ey-$sy)/$sy*100) : 0,
   elapsed_s => (($aN->{"time"}||0)-($a0->{"time"}||0)),
  };
  $state->{"lattice_drift"}=$drift_summary;
  $state->{"volume_drift"}=$drift_summary;
  log_line(sprintf(
   "volume drift: anchors=%d corrected=%d white_y %.3f->%.3f (%.2f%%) over %ds (every %ds / %d patches)",
   $rep->{"anchors"}||0,$rep->{"corrected"}||0,$sy,$ey,$drift_summary->{"dy_pct"}||0,
   $drift_summary->{"elapsed_s"}||0,$drift_interval_s,$drift_interval_patches));
 }

 # Last profile patch is often a saturated primary (e.g. blue). Leave it up
 # during the multi-minute cube solve and WOLEDs burn. Blank to black/stop
 # before generate (same idea as greyscale completion pattern cleanup).
 blank_display_for_solve($config,$state);

 # Export cube size is operator-selected. TV payload geometry is resolved
 # independently from the connected TV's reviewed platform profile.
 my $cube_size=int($config->{"solve_cube_size"}||17);
 $cube_size=17 unless($cube_size==17 || $cube_size==33 || $cube_size==65);
 my $payload_grid=lg_payload_grid_for_config($config);
 die "LG 3D LUT platform geometry is unknown; refusing to generate or upload a TV payload\n"
  if($upload_requested && !$config->{"fixture_mode"} && !$payload_grid);
 $payload_grid=33 if(!$payload_grid && $config->{"fixture_mode"});
 my $capability_generation=(ref($config->{"lg_generation"}) eq "HASH")
  ? $config->{"lg_generation"}
  : ((ref($config->{"preflight_lg_generation"}) eq "HASH") ? $config->{"preflight_lg_generation"} : {});
 my $resolved_capabilities=(keys(%{$capability_generation}) ? eval { resolve_lg_capabilities($capability_generation) } : undef);
 if(ref($resolved_capabilities) eq "HASH") {
  $state->{"capability_profile"}={
   capability_profile_id=>$resolved_capabilities->{"capability_profile_id"},
   capability_profile_hash=>$resolved_capabilities->{"capability_profile_hash"},
   capability_match_status=>$resolved_capabilities->{"match_status"},
   capability_library_version=>$resolved_capabilities->{"library_version"},
   applied_profiles=>$resolved_capabilities->{"applied_profiles"},
   calibration=>$resolved_capabilities->{"data"}{"calibration"},
  };
 }
 $state->{"phase"}="building";
 $state->{"current_name"}="Building 3D LUT";
 $state->{"solve_cube_size"}=$cube_size;
 $state->{"cube_lut_size"}=$cube_size;
 $state->{"solve_progress_pct"}=10;
 $state->{"message"}=($method eq "ramp")
  ? "Applying drift correction and solving ${cube_size}-point cube plus ${payload_grid}-point LG payload"
  : (is_volume_profile_method($method))
   ? "Solving $method matrix + per-node residuals".($volume_drift_on?" (drift-corrected)":"").", ${cube_size}-point cube plus ${payload_grid}-point LG payload"
   : ($method eq "imported")
    ? "Resampling imported .cube to ${cube_size}-point cube plus ${payload_grid}-point LG payload"
    : "Solving matrix ${cube_size}-point cube plus ${payload_grid}-point LG payload";
 write_state($state);

 my ($model,$cube_u16,$payload_u16,$preview_nodes);
 if($method eq "imported") {
  ($model,$cube_u16,$payload_u16)=build_imported_lut($config,$state,$cube_size,$payload_grid);
 } else {
 # Volume profiling (lattice / skeleton / hybrid) uses the same solve as the
 # offline lattice path: white-preserving matrix baseline from W/R/G/B/K
 # corner kinds, then bounded residuals from all percent-named nodes.
 # model_from_readings("matrix") ignores interior "node" kinds for the 3x3.
 $model=model_from_readings(is_volume_profile_method($method) ? "matrix" : $method,\@profile_readings,$config);
 if(is_volume_profile_method($method)) {
  my @nodes;
  foreach my $entry (@profile_readings) {
   next if(ref($entry) ne "HASH");
   my $nm=(ref($entry->{"step"}) eq "HASH" ? $entry->{"step"}{"name"} : "")||"";
   next unless($nm =~ m{^([0-9.]+)/([0-9.]+)/([0-9.]+)$});
   my $xyz=reading_xyz($entry->{"reading"});
   next if(!$xyz);
   push @nodes,{ fr=>$1/100, fg=>$2/100, fb=>$3/100, xyz=>$xyz };
  }
  $state->{"lattice_nodes"}=scalar(@nodes);
  if(!$config->{"solve_matrix_only"}) {
   # Hybrid/skeleton: keep forward_model for generate (full measured inverse).
   # Lattice without multi-level ramps: matrix + baseline-relative residual.
   my $fm=(forward_model_method($method) && !$config->{"solve_disable_forward_model"})
    ? build_measured_forward_model($model,\@nodes,$config) : undef;
   if(ref($fm) eq "HASH") {
    $model->{"forward_model"}=$fm;
    $state->{"lattice_solve"}={ mode=>"measured_inverse", forward_ramp_levels=>$fm->{"ramp_levels"},
     forward_vol_levels=>$fm->{"vol_axis_levels"}, forward_nonadd_rms=>$fm->{"nonadd_rms"},
     forward_nonadd_count=>$fm->{"nonadd_count"} };
   } else {
    my ($grid,$report)=build_residual_grid($model,\@nodes,$config);
    if($grid) {
     $model->{"residual_grid"}=$grid;
     $state->{"lattice_solve"}={ mode=>"matrix_plus_residuals", (ref($report) eq "HASH" ? %{$report} : ()) };
    } else {
     $state->{"lattice_solve"}={ mode=>"matrix_only", residual_skip_reason=>(ref($report) eq "HASH" ? $report->{"reason"} : "unavailable") };
    }
   }
  } else {
   $state->{"lattice_solve"}={ mode=>"matrix_only" };
  }
  $model->{"method"}=$method;
  log_line("$method profile solve: nodes=".scalar(@nodes)." mode=".(($state->{"lattice_solve"}||{})->{"mode"}||""));
  eval {
   my $dbgdir=$config->{"lut_dir"}||"/var/lib/PGenerator/lg/luts";
   my $dbg="$dbgdir/lattice_debug_".time().".json";
   my %dump=(
    method=>$method, signal_mode=>$config->{"signal_mode"},
    target_gamut=>$model->{"target_gamut"}, target_gamma=>$model->{"target_gamma"},
    solve_matrix_only=>($config->{"solve_matrix_only"}?1:0),
    white_y=>$model->{"white_y"}, black=>$model->{"black"},
    contrib_100=>{ map { ($_ => $model->{"contrib"}{$_}{100}) } qw(red green blue) },
    drift=>$state->{"lattice_drift"},
    residual_report=>$state->{"lattice_solve"},
    residual_grid=>$model->{"residual_grid"},
    nodes=>\@nodes,
   );
   if(open(my $df,">",$dbg)) { print $df $json->encode(\%dump); close($df); log_line("lattice debug dump: $dbg"); }
  };
  log_line("lattice debug dump error: $@") if($@);
 }
 $state->{"message"}="Generating ${cube_size}-point export cube (".($cube_size**3)." nodes) plus ${payload_grid}-point LG payload";
 $state->{"current_name"}="Generating ${cube_size}³ cube";
 $state->{"solve_progress_pct"}=40;
 write_state($state);
 ($cube_u16,$preview_nodes)=generate_lut_cube($model,$cube_size);
 $state->{"message"}="Generating ${payload_grid}-point LG upload payload";
 $state->{"current_name"}="Generating ${payload_grid}³ payload";
 $state->{"solve_progress_pct"}=70;
 write_state($state);
 $payload_u16=generate_lut_lg_payload($model,$payload_grid);
 $state->{"lut_build"}{"grid"}=lut_build_grid($payload_u16) if(ref($state->{"lut_build"}) eq "HASH");
 }
 my $export=export_lut($cube_u16,$payload_u16,$model,$config,$cube_size);
 # A standalone shadow fix reloads a LUT that is already in Calibration
 # History. Point the run at those files and drop the copy just exported, so
 # each run does not add an identical LUT to the list.
 if(($shadow_fix_only || $fine_tune_only) && ref($export) eq "HASH") {
  my ($src_cube,$src_bin)=($config->{"imported_cube_path"}||"",$config->{"imported_payload_path"}||"");
  my ($new_cube,$new_bin)=($export->{"cube_path"}||"",$export->{"payload_path"}||"");
  if($src_cube ne "" && $src_bin ne "" && -f $src_cube && -f $src_bin
   && $new_bin ne "" && $new_bin ne $src_bin && -f $new_bin && (-s $new_bin) == (-s $src_bin)) {
   (my $new_json=$new_cube)=~s/\.cube$/.json/;
   unlink($new_bin,$new_cube);
   unlink($new_json) if($new_json ne $new_cube);
   $export->{"cube_path"}=$src_cube;
   $export->{"payload_path"}=$src_bin;
   $export->{"reused_saved_lut"}=json_true();
  }
 }
 $state->{"export"}=$export;
 $state->{"signal_mode"}=$model->{"signal_mode"};
 $state->{"target_gamut"}=$model->{"target_gamut"};
 $state->{"target_gamma"}=$model->{"signal_gamma"}||$model->{"target_gamma"};
 $state->{"lut_solve_gamma"}=$model->{"target_gamma"};
 $state->{"white_y"}=$model->{"white_y"};
 $state->{"chromatic_white_y"}=$model->{"chromatic_white_y"};
 $state->{"wrgb_white_ratio"}=$model->{"wrgb_white_ratio"};
 $state->{"wrgb_compensation_active"}=json_bool(($model->{"wrgb_white_ratio"}||1) > 1.0001);
 $state->{"wrgb_comp_source"}=$model->{"wrgb_comp_source"}||"auto";
 $state->{"wrgb_chroma_luma_comp"}=json_bool($model->{"wrgb_chroma_luma_comp"});
 $state->{"wrgb_mid_sat_matrix_blend"}=json_bool($model->{"wrgb_mid_sat_matrix_blend"});
 $state->{"wrgb_mid_sat_matrix_blend_strength"}=$model->{"wrgb_mid_sat_matrix_blend_strength"};
 $state->{"drift"}=$model->{"drift"};
 $state->{"neutral_axis_source"}=$model->{"neutral_axis_source"};
 $state->{"neutral_axis_identity"}=json_bool($model->{"neutral_axis_identity"});
 $state->{"neutral_neighborhood_identity_enabled"}=json_bool($model->{"neutral_neighborhood_identity_enabled"});
 $state->{"lg_generation"}=$config->{"lg_generation"} if(ref($config->{"lg_generation"}) eq "HASH");
 $state->{"cube_lut_size"}=$cube_size;
 $state->{"solve_cube_size"}=$cube_size;
 $state->{"payload_lut_size"}=$payload_grid;
 $state->{"payload_bits"}=12;
 $state->{"payload_axis_order"}="R fastest, G middle, B slowest";
 $state->{"payload_channel_order"}="RGB values per node";
 $state->{"lut_preview_nodes"}=$preview_nodes;
 write_state($state);

 if($upload_requested && !$config->{"fixture_mode"}) {
  my $probe=undef;
  # A standalone shadow fix reloads a LUT this TV already took, so the unity
  # round-trip probe (which would blank the LUT first) is skipped for it too.
  if(($retry_upload_only || $shadow_fix_only || $fine_tune_only) && ($config->{"upload_command"}||"") ne "") {
   $probe={
    status => "ok",
    upload_supported => json_true(),
    upload_command => $config->{"upload_command"},
    get_command => $config->{"get_command"}||"",
    message => "Reusing the upload contract verified by the original run.",
    retry_upload_only => json_true(),
   };
  } elsif(ref($unity_reset) eq "HASH" && ($unity_reset->{"status"}||"") eq "ok" && $unity_reset->{"upload_verified"}) {
   $probe={
    status => "ok",
    upload_supported => json_true(),
    upload_command => $unity_reset->{"upload_command"}||"",
    get_command => $unity_reset->{"get_command"}||"",
    message => "3D LUT upload path verified by the pre-profile unity reset.",
    reset_to_unity => json_true(),
   };
  } elsif($fine_tune_only || lc($config->{"method"}||"") eq "imported") {
   # A finished LUT needs no unity round trip first. The upload finds the
   # command and checks the write itself, and it also covers the sets that
   # cannot read a LUT back, where the probe can never succeed.
   $probe={
    status => "ok",
    upload_supported => json_true(),
    upload_command => "",
    get_command => "",
    message => "The upload checks its own write.",
   };
  } else {
   $state->{"phase"}="upload_probe";
   $state->{"current_name"}="Probing LG 3D LUT upload";
   $state->{"message"}="Round-tripping a unity ${payload_grid}x${payload_grid}x${payload_grid} payload before upload";
   write_state($state);
   $probe=api_json("POST","/api/lg/3d-lut/probe",{
    picture_mode => $config->{"picture_mode"}||"",
    signal_mode => $config->{"signal_mode"}||"",
    write_probe => json_true(),
    helper_timeout => 190,
   },210);
  }
   $state->{"upload_probe"}=$probe;
  if(ref($probe) eq "HASH" && $probe->{"status"} eq "ok" && $probe->{"upload_supported"}) {
   $state->{"phase"}="upload";
   $state->{"current_name"}="Uploading LG 3D LUT";
   $state->{"message"}="Writing generated ".signal_mode_label($config->{"signal_mode"})." ".target_gamut_label($config->{"target_gamut"})." 3D LUT";
   $state->{"upload_status"}="requesting";
   $state->{"upload_started_at"}=int(time()*1000);
   my $full_workflow_upload=(ref($config) eq "HASH" && $config->{"full_workflow"}) ? 1 : 0;
   my $hold_for_hdr_tone_map=autocal3d_full_workflow_requires_hdr_tone_map($config);
   $state->{"upload_request"}={
    picture_mode => $config->{"picture_mode"}||"",
    signal_mode => $config->{"signal_mode"}||"",
    payload_path => $export->{"payload_path"},
    upload_command => $probe->{"upload_command"}||"",
    get_command => $probe->{"get_command"}||"",
    helper_timeout => 220,
    api_timeout => 240,
    # HDR Full AutoCal: the greyscale stage already opened CAL_START and uploaded
    # an identity 3D LUT container. We must INHERIT that CAL_START (skip our
    # own CAL_START) and KEEP it active (skip our own CAL_END) so the
    # subsequent tone-map upload can land inside the same session. The reference's
    # HDR OLED DPG flow (relay capture) uses a single CAL_START across the
    # DPG, the 3D LUT, and the tone map -- same pattern. SDR has no tone-map
    # stage, so its verified 3D upload must close normally before the optional
    # final DPG smoothing upload starts its own bounded session.
    ($hold_for_hdr_tone_map
     ? (keep_calibration_mode=>json_true(),calibration_mode_active=>json_bool(!($retry_upload_only || $shadow_fix_only)))
     : ()),
   };
   $state->{"upload_supported"}=json_true();
   log_line("3D LUT upload request start: payload=".($export->{"payload_path"}||"").", upload=".($probe->{"upload_command"}||"").", get=".($probe->{"get_command"}||"").", full_workflow=".($full_workflow_upload?1:0).", hold_for_hdr_tone_map=".($hold_for_hdr_tone_map?1:0));
   write_state($state);
   my $upload=upload_3d_lut_when_ready($state,$state->{"upload_request"});
   $state->{"upload"}=$upload;
   preserve_unconfirmed_lg_calibration_session($state,$upload,"3D LUT write");
   $state->{"upload_completed_at"}=int(time()*1000);
   $state->{"upload_status"}=(ref($upload) eq "HASH" && ($upload->{"status"}||"") ne "") ? ($upload->{"status"}||"") : "invalid-response";
   $state->{"upload_message"}=(ref($upload) eq "HASH") ? ($upload->{"message"}||"") : "";
   $state->{"upload_error_code"}=(ref($upload) eq "HASH") ? ($upload->{"error_code"}||"") : "";
   # upload_supported describes the verified command capability. A transient
   # connection/write failure does not make the model unsupported.
   $state->{"upload_supported"}=json_true();
   $state->{"upload_verified"}=(ref($upload) eq "HASH" && $upload->{"upload_verified"}) ? json_true() : json_false();
   $state->{"upload_verify_contract"}=(ref($upload) eq "HASH") ? ($upload->{"upload_verify_contract"}||"") : "";
   $state->{"upload_readback_unavailable"}=(ref($upload) eq "HASH" && $upload->{"readback_unavailable"}) ? json_true() : json_false();
   $state->{"upload_readback_unavailable_reason"}=(ref($upload) eq "HASH") ? ($upload->{"readback_unavailable_reason"}||"") : "";
   $state->{"upload_attempt_count"}=(ref($upload) eq "HASH") ? ($upload->{"transport_attempt_count"}||1)+0 : 1;
   $state->{"upload_retry_count"}=(ref($upload) eq "HASH") ? ($upload->{"transport_retry_count"}||0)+0 : 0;
   $state->{"upload_retry_exhausted"}=(ref($upload) eq "HASH" && $upload->{"retry_exhausted"}) ? json_true() : json_false();
   my $upload_message=$state->{"upload_message"}||"";
   $state->{"upload_api_timeout"}=($upload_message=~/Web UI API timed out/i) ? json_true() : json_false();
   $state->{"upload_helper_timeout"}=($upload_message=~/did not finish .* within \d+s|timed out/i && $upload_message!~/Web UI API timed out/i) ? json_true() : json_false();
   $state->{"upload_json_error"}=($upload_message=~/Invalid Web UI API response|LG helper execution failed/i) ? json_true() : json_false();
    log_line("3D LUT upload response: status=".($state->{"upload_status"}||"").", verified=".($state->{"upload_verified"}?1:0).", contract=".($state->{"upload_verify_contract"}||"").", readback_unavailable=".($state->{"upload_readback_unavailable"}?1:0).", reason=".($state->{"upload_readback_unavailable_reason"}||"").", message=".$upload_message);
    write_state($state);
    # Full autocal: after the 3D LUT upload, upload the HDR tone map inside
    # the SAME active CAL_START session (the 3D LUT upload used
    # keep_calibration_mode=true). The reference uploads the tone map LAST in its
    # single CAL_START -- the tone map helper sends CAL_END on its own.
    # Source: greyscale stage's hdr20_1d_tonemap_peak_luminance + DPG array
    # (the WebUI passes them through full_workflow_peak_luminance /
    # full_workflow_dpg_data so the 3D worker doesn't have to read the
    # greyscale state file directly).
    if($hold_for_hdr_tone_map && ($state->{"upload_status"}||"") eq "ok" && $state->{"upload_verified"}) {
     my $tone_peak=0;
     my $tone_dpg=undef;
     if(ref($config) eq "HASH") {
      if(defined($config->{"full_workflow_peak_luminance"}) && $config->{"full_workflow_peak_luminance"}+0 > 0) {
       $tone_peak=$config->{"full_workflow_peak_luminance"}+0;
      } elsif(defined($config->{"hdr20_1d_tonemap_peak_luminance"}) && $config->{"hdr20_1d_tonemap_peak_luminance"}+0 > 0) {
       $tone_peak=$config->{"hdr20_1d_tonemap_peak_luminance"}+0;
      }
      if(ref($config->{"full_workflow_dpg_data"}) eq "ARRAY" && scalar(@{$config->{"full_workflow_dpg_data"}}) == 3072) {
       $tone_dpg=$config->{"full_workflow_dpg_data"};
      } elsif(ref($config->{"hdr20_1d_dpg_data"}) eq "ARRAY" && scalar(@{$config->{"hdr20_1d_dpg_data"}}) == 3072) {
       $tone_dpg=$config->{"hdr20_1d_dpg_data"};
      }
     }
     if($tone_peak > 0) {
      $state->{"phase"}="tone_map_upload";
      $state->{"current_name"}="Uploading HDR tone map";
      $state->{"message"}="Uploading 1D_TONEMAP_PARAM (peak=".sprintf("%.2f",$tone_peak)." nits) inside the same CAL_START as the 3D LUT";
      write_state($state);
      log_line("3D LUT stage: tone map upload start (peak=".sprintf("%.4f",$tone_peak)." nits, dpg=".((ref($tone_dpg) eq "ARRAY") ? scalar(@{$tone_dpg})." ints" : "none").")");
      my $tone_req={
       picture_mode => $config->{"picture_mode"}||"",
       peak_luminance => $tone_peak+0,
       ddc_layout => "hdr20",
       keep_calibration_mode => json_true(),
       calibration_mode_active => json_true(),
       helper_timeout => 90,
      };
      $tone_req->{"dpg_data"}=$tone_dpg if(ref($tone_dpg) eq "ARRAY");
      my $tone_resp=api_json("POST","/api/lg/hdr-tone-map/upload",$tone_req,105);
      $state->{"tone_map_upload"}=$tone_resp;
      preserve_unconfirmed_lg_calibration_session($state,$tone_resp,"HDR tone-map write");
      my $tone_status=(ref($tone_resp) eq "HASH") ? ($tone_resp->{status}//"") : "invalid-response";
      my $tone_message=(ref($tone_resp) eq "HASH") ? ($tone_resp->{message}//"") : "";
      $state->{"tone_map_upload_status"}=$tone_status;
      $state->{"tone_map_upload_message"}=$tone_message;
      $state->{"tone_map_upload_error_code"}=(ref($tone_resp) eq "HASH") ? ($tone_resp->{error_code}//"") : "";
      $state->{"tone_map_uploaded"}=($tone_status eq "ok" && !$tone_resp->{"tone_map_skipped"}) ? json_true() : json_false();
      $state->{"tone_map_skipped"}=json_true() if($tone_status eq "ok" && $tone_resp->{"tone_map_skipped"});
      $state->{"tone_map_upload_peak_luminance"}=$tone_peak+0;
      log_line("3D LUT stage: tone map upload response status=".$tone_status.", message=".$tone_message);
      write_state($state);
     } else {
     log_line("3D LUT stage: full_workflow tone map upload skipped -- no peak luminance in config");
      $state->{"tone_map_upload_status"}="error";
      $state->{"tone_map_upload_error_code"}="lg-tone-map-peak-missing";
      $state->{"tone_map_upload_message"}="HDR tone-map finalisation cannot continue because the 3D worker did not receive a measured peak luminance";
      $state->{"tone_map_uploaded"}=json_false();
      $state->{"calibration_mode"}=json_true();
      $state->{"calibration_end_retry_forbidden"}=json_true();
      $state->{"calibration_recovery_required"}=json_true();
      $state->{"calibration_recovery_message"}="HDR tone-map finalisation is missing the measured peak luminance. No fallback CAL_END will be sent from another connection. Restart the TV before another calibration.";
      write_state($state);
     }
    }
   } else {
    $state->{"upload_supported"}=(ref($probe) eq "HASH" && $probe->{"upload_supported"}) ? json_true() : json_false();
    $state->{"message"}="3D LUT upload probe did not verify; export kept";
   }
  }

 # HDR20 post-cal shadow correction -- runs AFTER the 3D LUT + tone-map
 # commit (operator-approved reorder, 2026-07-03) so the trim converges
 # against the final viewing state: real cube + tone map committed, cal
 # mode off. The order test on the C1 verified +-2% luminance and
 # dxy <= 0.0016 at 15-35% where the pre-profile order left +4-10%
 # residuals and chroma error. The sub trims via single-socket binds
 # (the cube + tone-map slots persist through DPG-only sessions), then
 # re-establishes a held session with the corrected DPG and an identity
 # container staged; the re-commit below uploads the REAL cube back into
 # that session and re-sends the tone map with the corrected DPG --
 # CAL_END lands everything. Eval-guarded: a shadow failure leaves the
 # already-committed base calibration intact.
 if($retry_upload_only && $config->{"retry_shadow_finalisation_only"}) {
  $state->{"postcal_shadow_recommit_lut_status"}=($state->{"upload_verified"} ? "ok" : ($state->{"upload_status"}||"error"));
  $state->{"postcal_shadow_recommit_lut_detail"}=$state->{"upload"} if(ref($state->{"upload"}) eq "HASH");
  $state->{"postcal_shadow_recommit_tonemap_status"}=$state->{"tone_map_upload_status"}||"error";
  $state->{"postcal_shadow_recommit_tonemap_detail"}=$state->{"tone_map_upload"} if(ref($state->{"tone_map_upload"}) eq "HASH");
  $state->{"postcal_shadow_retry_reused_dpg"}=json_true();
  write_state($state);
 }
 if(lc(($config->{"signal_mode"}||"")) eq "hdr10"
   && $config->{"lg_autocal_hdr20_postcal_shadow_enable"}
   && $config->{"full_workflow"}
   && !$config->{"retry_shadow_finalisation_only"}
   && ($state->{"tone_map_upload_status"}||"") eq "ok"
   && ref($export) eq "HASH" && ($export->{"payload_path"}||"") ne "" && -f $export->{"payload_path"}) {
  eval {
   $state->{"phase"}="postcal_shadow";
   $state->{"current_name"}="HDR20 post-cal shadow correction";
   $state->{"message"}="Trimming the DPG shadow band against the committed calibration";
   write_state($state);
   run_hdr20_postcal_shadow_correction($config,$state,undef);
   my $_sb=$state->{"hdr20_postcal_shadow"};
   if(ref($_sb) eq "HASH") {
    $state->{"message"}=hdr20_postcal_standalone_summary($_sb);
   }
   # Re-commit: the sub left a held session (corrected DPG + identity
   # container staged). Upload the real cube into it, then the tone map
   # with the corrected DPG (the sub stored it in full_workflow_dpg_data).
   # Re-commit the calibrated 3D LUT into the held shadow session, then the
   # corrected tone map. The upload endpoint retries transport failures on a
   # fresh socket itself; capture the full response detail
   # (status/message/contract/verified) for BOTH uploads
   # so a failure is diagnosable instead of a bare status=error. Flag a
   # LUT-failed/tonemap-ok mismatch loudly — that leaves the panel with a
   # shadow-adjusted tone map over a stale LUT, which visibly degrades the
   # result and must never be silent.
   my $_shadow_upload_detail=sub {
    my($r)=@_;
    return { status => "invalid-response" } if(ref($r) ne "HASH");
    return {
     status => ($r->{status}//""),
     message => ($r->{message}//""),
     error_code => ($r->{error_code}//""),
     upload_verified => $r->{upload_verified} ? JSON::PP::true : JSON::PP::false,
     upload_verify_contract => ($r->{upload_verify_contract}//""),
     readback_unavailable => $r->{readback_unavailable} ? JSON::PP::true : JSON::PP::false,
     repair_hint => ($r->{repair_hint}//""),
    };
   };
   my $_lut_req=sub {
    return {
     picture_mode => $config->{"picture_mode"}||"",
     signal_mode => $config->{"signal_mode"}||"",
     payload_path => $export->{"payload_path"},
     upload_command => $config->{"upload_command"}||"BT2020_3D_LUT_DATA",
     get_command => $config->{"get_command"}||"GET_3D_LUT_DATA",
     helper_timeout => 220,
     api_timeout => 240,
     keep_calibration_mode => json_true(),
     calibration_mode_active => json_true(),
    };
   };
   my $shadow_lut=api_json("POST","/api/lg/3d-lut/upload",$_lut_req->(),240);
   preserve_unconfirmed_lg_calibration_session($state,$shadow_lut,"HDR shadow 3D LUT write");
   my $sl_detail=$_shadow_upload_detail->($shadow_lut);
   my $sl_status=$sl_detail->{status}||"";
   $sl_status="error" if($sl_status eq "ok" && !$sl_detail->{upload_verified});
   $state->{"postcal_shadow_recommit_lut_status"}=$sl_status;
   $state->{"postcal_shadow_recommit_lut_detail"}=$sl_detail;
   log_line("HDR20 shadow-after re-commit: 3D LUT upload status=".$sl_status.(($sl_status ne "ok" && ($sl_detail->{message}||"") ne "")?(" (".$sl_detail->{message}.")"):""));
   my $shadow_peak=0;
   $shadow_peak=$config->{"full_workflow_peak_luminance"}+0 if(defined($config->{"full_workflow_peak_luminance"}) && $config->{"full_workflow_peak_luminance"}+0 > 0);
   my $shadow_tone_req={
    picture_mode => $config->{"picture_mode"}||"",
    peak_luminance => $shadow_peak,
    ddc_layout => "hdr20",
    keep_calibration_mode => json_true(),
    calibration_mode_active => json_true(),
    helper_timeout => 90,
   };
   $shadow_tone_req->{"dpg_data"}=$config->{"full_workflow_dpg_data"} if(ref($config->{"full_workflow_dpg_data"}) eq "ARRAY" && scalar(@{$config->{"full_workflow_dpg_data"}}) == 3072);
   my $shadow_tone=api_json("POST","/api/lg/hdr-tone-map/upload",$shadow_tone_req,105);
   preserve_unconfirmed_lg_calibration_session($state,$shadow_tone,"HDR shadow tone-map write");
   my $st_detail=$_shadow_upload_detail->($shadow_tone);
   my $st_status=$st_detail->{status}||"";
   $state->{"postcal_shadow_recommit_tonemap_status"}=$st_status;
   $state->{"postcal_shadow_recommit_tonemap_detail"}=$st_detail;
   log_line("HDR20 shadow-after re-commit: tone map upload status=".$st_status.(($st_status ne "ok" && ($st_detail->{message}||"") ne "")?(" (".$st_detail->{message}.")"):""));
   # LUT failed but tone map succeeded = stale-LUT/fresh-tonemap mismatch.
   # Surface it loudly so it is never a silent "worse result" mystery.
   if($sl_status ne "ok" && $st_status eq "ok") {
    $state->{"postcal_shadow_recommit_mismatch"}=JSON::PP::true;
    $state->{"postcal_shadow_recommit_mismatch_note"}="3D LUT re-commit failed but tone map succeeded — the panel may be running a shadow-adjusted tone map over a stale 3D LUT. Re-upload the 3D LUT manually.";
    log_line("HDR20 shadow-after re-commit MISMATCH: 3D LUT failed (".$sl_detail->{message}.") but tone map ok — manual 3D LUT re-upload needed");
   } else {
    $state->{"postcal_shadow_recommit_mismatch"}=JSON::PP::false;
   }
   write_state($state);
   1;
  } or do {
   my $shadow_err=$@ || "HDR20 post-cal shadow correction failed";
   $shadow_err=~s/[\r\n]+/ /g;
   # Canonical rethrow: the substitution above turned "cancelled\n" into
   # "cancelled " and the outermost handler matches the bare word.
   die "cancelled\n" if($shadow_err =~ /^cancelled\s*$/i);
   if(ref($state->{"hdr20_postcal_shadow"}) ne "HASH") { $state->{"hdr20_postcal_shadow"}={}; }
   $state->{"hdr20_postcal_shadow"}->{"status"}="error";
   $state->{"hdr20_postcal_shadow"}->{"note"}=($state->{"hdr20_postcal_shadow"}->{"note"}||"")." eval error: ".$shadow_err;
   write_state($state);
   log_line("HDR20 post-cal shadow correction (after commit) eval error: ".$shadow_err);
 };
 }

 # Never advance to post-cal reads (or report success) when a requested TV
 # commit is incomplete. The generated files remain on disk and the UI can
 # restart only this commit/finalisation phase without re-measuring the panel.
 my $commit_error=autocal3d_commit_error($config,$state);
 if($commit_error ne "") {
  my $retry_export=ref($state->{"export"}) eq "HASH" ? $state->{"export"} : {};
  my $can_retry=(!$fine_tune_only && -f ($retry_export->{"cube_path"}||"") && -f ($retry_export->{"payload_path"}||"")) ? 1 : 0;
  $state->{"upload_retry_available"}=json_bool($can_retry);
  $state->{"upload_retry_reason"}=$commit_error;
  $state->{"phase"}="upload_failed";
  $state->{"current_name"}="3D LUT was not committed to the TV";
  $state->{"message"}=$commit_error;
  write_state($state);
  die "$commit_error\n";
 }
 $state->{"terminal_commit_verified"}=json_true() if($upload_requested && !$config->{"fixture_mode"});
 write_state($state);

 $config->{"low_light_expected_white_y"}=$model->{"white_y"}+0
  if(ref($model) eq "HASH" && defined($model->{"white_y"}) && ($model->{"white_y"}+0) > 0);
 $config->{"low_light_expected_black_y"}=$model->{"black"}[1]+0
  if(ref($model) eq "HASH" && ref($model->{"black"}) eq "ARRAY" && defined($model->{"black"}[1]) && ($model->{"black"}[1]+0) >= 0);

 run_fine_tune($config,$state,$export,$cube_u16,$payload_u16,$cube_size,$payload_grid) if($fine_tune_only);

 if($config->{"post_check"} && !$config->{"fixture_mode"}
   && (!$upload_requested || $state->{"upload_verified"})) {
  my @post=post_check_steps($config);
  $state->{"phase"}="post_check";
  $state->{"post_check_total"}=scalar(@post);
 for(my $i=0;$i<@post;$i++) {
  die "cancelled\n" if(cancelled());
  my $step=$post[$i];
  $state->{"current_step"}=$i+1;
  $state->{"total_steps"}=scalar(@post);
  $state->{"post_check_current"}=$i+1;
  $state->{"current_name"}=$step->{"name"};
  $state->{"message"}="Post-check ".($i+1)."/".scalar(@post);
  write_state($state);
    my $expected_post_target=post_check_target_xyz(
     $step,$model->{"white_y"}||100,
     $model->{"target_gamma"}||$config->{"target_gamma"}||"bt1886",
     $model->{"black"},$model->{"target_gamut"}||$config->{"target_gamut"}||"bt709",
     $model->{"chromatic_white_y"},$model->{"target_context"});
   $step->{"target_Y"}=$expected_post_target->[1]
    if(ref($expected_post_target) eq "ARRAY" && defined($expected_post_target->[1]));
   my ($reading,$error)=read_step($config,$step,$state);
   die "$error\n" if($error);
   my $post_entry={ %{$reading}, name=>$step->{"name"} };
   eval {
   my $measured=reading_xyz($reading);
   die "post-check reading is not representable\n" if(!$measured);
   my $target=$expected_post_target;
   $post_entry->{"target_X"}=$target->[0];
   $post_entry->{"target_Y"}=$target->[1];
   $post_entry->{"target_Z"}=$target->[2];
   my $sum=($target->[0]||0)+($target->[1]||0)+($target->[2]||0);
   if($sum > 0 && ($target->[1]||0) > 0) {
    $post_entry->{"target_x"}=$target->[0]/$sum;
    $post_entry->{"target_y"}=$target->[1]/$sum;
    $post_entry->{"target_Yn"}=$target->[1]/($model->{"white_y"}||100);
   }
   my $de_white_y=$model->{"white_y"}||100;
   $post_entry->{"delta_e_2000"}=delta_e_2000_xyz(
    $measured,$target,
    # Lab is referred to the white being calibrated to, so a neutral patch
    # on that white scores as neutral. D65 unless another white was chosen.
    (ref($AUTOCAL3D_TARGET_WHITE) eq "ARRAY" && $AUTOCAL3D_TARGET_WHITE->[1] > 0)
     ? [$AUTOCAL3D_TARGET_WHITE->[0]/$AUTOCAL3D_TARGET_WHITE->[1]*$de_white_y,$de_white_y,
        (1-$AUTOCAL3D_TARGET_WHITE->[0]-$AUTOCAL3D_TARGET_WHITE->[1])/$AUTOCAL3D_TARGET_WHITE->[1]*$de_white_y]
     : [0.95047*$de_white_y,$de_white_y,1.08883*$de_white_y],
    "signed_linear");
   1;
  };
  if($@) {
   # A verification patch whose scoring failed must stay visible: record the
   # failure so summarize_post_check counts it instead of silently improving
   # the post-check mean/max by omission.
   my $score_error=$@; $score_error =~ s/\s+$//;
   $post_entry->{"score_error"}=$score_error;
   log_line("post-check scoring failed for ".($step->{"name"}||"?").": $score_error");
  }
  if(($step->{"name"}||"") =~ /^Sat\s+([A-Za-z]+)\s+([0-9.]+)%/) {
   $post_entry->{"series_color"}=$1;
   $post_entry->{"sat_pct"}=$2+0;
  }
  $post_entry->{"r_code"}=$step->{"r"};
  $post_entry->{"g_code"}=$step->{"g"};
  $post_entry->{"b_code"}=$step->{"b"};
  $post_entry->{"phase"}="post_check";
  $post_entry->{"kind"}="post";
   push @{$state->{"post_check_readings"}},$post_entry;
   $state->{"post_check_white_y"}=$model->{"white_y"}||100;
   write_state($state);
  }
  $state->{"post_check_summary"}=summarize_post_check($state->{"post_check_readings"});
 }

 # ---- Final shadow smoothing: the LAST thing that touches the 1D DPG ----
 # Everything upstream that rewrites the curve has run by now: the 3D LUT
 # upload, the HDR tone-map upload (which carries its own dpg_data payload), the
 # post-cal shadow fix (which uploads a corrected curve and refreshes
 # full_workflow_dpg_data), and post_check. Smoothing earlier -- in the
 # greyscale worker -- was silently overwritten by those two uploads, which is
 # why it moved here.
 #
 # Uploaded with keep_calibration_mode/calibration_mode_active false so the
 # panel BINDs the curve and exits calibration mode, matching the $bind_dpg
 # shape used by the shadow fix. On any failure the previously committed curve
 # is left alone and the run still completes.
 if(!cancelled()) {
  my $final_dpg;
  if(ref($config->{"full_workflow_dpg_data"}) eq "ARRAY" && scalar(@{$config->{"full_workflow_dpg_data"}}) == 3072) {
   $final_dpg=$config->{"full_workflow_dpg_data"};
  } elsif(ref($config->{"hdr20_1d_dpg_data"}) eq "ARRAY" && scalar(@{$config->{"hdr20_1d_dpg_data"}}) == 3072) {
   $final_dpg=$config->{"hdr20_1d_dpg_data"};
  }
  if(ref($final_dpg) eq "ARRAY") {
   my $measured=$config->{"hdr20_postcal_curve_measured"} ? 1 : 0;
   my ($smoothed,$changed)=$measured ? ($final_dpg,0) : smooth_dpg_low_end($final_dpg);
   # A standalone shadow fix has no greyscale run behind it to archive the
   # curve, so it always writes its final curve here and saves it to
   # Calibration History, smoothed or not. So does a tone mapping fix, whose
   # curve is not in the greyscale archive.
   my $archive_only=(($shadow_fix_only || $measured) && !$changed) ? 1 : 0;
   $smoothed=$final_dpg if($archive_only);
   if($changed || $archive_only) {
    $state->{"phase"}="dpg_shadow_smoothing";
    $state->{"current_name"}=$archive_only ? "Saving the corrected tone curve" : "1D DPG shadow smoothing";
    write_state($state);
    my $layout=lc($config->{"ddc_layout"}||"");
    my $smooth_resp=api_json("POST","/api/lg/1d-dpg/upload",{
     picture_mode => $config->{"picture_mode"}||"",
     ddc_layout => ($layout ne "" ? $layout : "hdr20"),
     signal_mode => $config->{"signal_mode"}||"hdr10",
     dpg_data => $smoothed,
     keep_calibration_mode => json_false(),
     calibration_mode_active => json_false(),
     helper_timeout => 90,
     # Snapshot the SMOOTHED curve into Calibration History so it is
     # restorable independently of the run's raw solve. The run archive keeps
     # the pre-smoothing curve, so both ends of the change stay recoverable.
     archive_history => json_true(),
     archive_variant => ($shadow_fix_only ? "shadow_fix" : "smoothed"),
     # Automation starts this worker with full_autocal_run_id only; reading
     # run_id alone archived every smoothed curve with an empty source_run.
     archive_run_id => ($config->{"full_autocal_run_id"}||$config->{"run_id"}||""),
     # The peak the tone map was built with, so a later standalone shadow
     # fix can rebuild the same tone map from this archive.
     archive_peak_luminance => (defined($config->{"full_workflow_peak_luminance"}) && $config->{"full_workflow_peak_luminance"}+0 > 0
      ? $config->{"full_workflow_peak_luminance"}+0 : undef),
    },120);
    preserve_unconfirmed_lg_calibration_session($state,$smooth_resp,"Final 1D DPG smoothing write");
    my $sm_ok=(ref($smooth_resp) eq "HASH" && (($smooth_resp->{status}//"") eq "ok")) ? 1 : 0;
    my $sm_msg=(ref($smooth_resp) eq "HASH")
     ? ((ref($smooth_resp->{message}) eq "ARRAY") ? join(" ",@{$smooth_resp->{message}}) : ($smooth_resp->{message}||""))
     : "no response";
    $state->{"dpg_shadow_smoothed"}=($sm_ok && !$archive_only) ? JSON::PP::true : JSON::PP::false;
    $state->{"dpg_shadow_smoothed_entries"}=$changed+0;
    $state->{"dpg_shadow_smoothed_message"}=$sm_msg;
    if($sm_ok) {
     $config->{"full_workflow_dpg_data"}=$smoothed;
     $config->{"hdr20_1d_dpg_data"}=$smoothed;
     log_line($archive_only ? "Final tone curve saved as measured"
      : "Final 1D DPG shadow smoothing: applied and uploaded (".$changed." entries changed, idx<=".dpg_smooth_blend_index().")");
    } else {
     log_line("Final 1D DPG shadow smoothing: upload FAILED, keeping the committed curve: ".$sm_msg);
     die (($state->{"calibration_recovery_message"}||$sm_msg)."\n") if(lg_calibration_end_retry_forbidden($state));
    }
    write_state($state);
   }
  } else {
   log_line("Final 1D DPG shadow smoothing: skipped (no committed 3072-value DPG in config)");
  }
 }

 if(!$fine_tune_only && !$shadow_fix_only && !$retry_upload_only && fine_tune_after_wanted($config,$state)) {
  # Measure with the picture settings the run is meant to end on.
  PGAutomationProcessing::enforce($config,$state,$LG_3D_SETTINGS_EPOCH,\&api_json,\&log_line);
  run_fine_tune_after($config,$state,$export,$model,$cube_u16,$payload_u16,$cube_size,$payload_grid);
 }

 # The final smoothing upload also exits CAL mode. Verify queued processing
 # before returning, so the next stage cannot inherit reset menu defaults.
 if (!$config->{fixture_mode}) {
  PGAutomationProcessing::enforce($config,$state,$LG_3D_SETTINGS_EPOCH,\&api_json,\&log_line);
  write_state($state);
 }
 # Every calibration session of the run has closed by now.
 my $gamut_note=($upload_requested && !$config->{"fixture_mode"})
  ? PGAutomationProcessing::restore_gamut($config,$state,\&api_json,\&log_line) : "";

 # Surface any null meter reads that had to be discarded during the run. They
 # were re-measured, so the LUT is sound, but a meter that dropped out once is
 # likely to do it again and the operator should know it happened.
 if(($state->{"null_reads"}||0) > 0) {
  my $patches=join(", ",@{ref($state->{"null_read_patches"}) eq "ARRAY" ? $state->{"null_read_patches"} : []});
  $state->{"null_read_warning"}="Discarded ".($state->{"null_reads"}+0)." null meter reading(s) and re-measured"
   .($patches ne "" ? " (".$patches.")" : "")."; check the meter mount and USB connection.";
  log_line($state->{"null_read_warning"});
 }
 $state->{"status"}="complete";
 $state->{"phase"}="complete";
 $state->{"current_name"}="LG 3D LUT Auto Cal complete";
 $state->{"message"}=$state->{"upload_verified"} ? "3D LUT exported, uploaded, and verified" : "3D LUT exported";
 $state->{"message"}.=". Fine tune: ".$state->{"fine_tune"}{"summary"}
  if(!$fine_tune_only && ref($state->{"fine_tune"}) eq "HASH" && ($state->{"fine_tune"}{"summary"}||"") ne "");
 my $shadow_result=ref($state->{"hdr20_postcal_shadow"}) eq "HASH" ? $state->{"hdr20_postcal_shadow"} : {};
 if(($shadow_result->{"status"}||"") eq "best_effort") {
  my $best=defined($shadow_result->{"best_worst"}) ? 100*($shadow_result->{"best_worst"}+0) : 0;
  my $limit=defined($shadow_result->{"tolerance"}) ? 100*($shadow_result->{"tolerance"}+0) : 0;
  $state->{"hdr20_postcal_shadow_warning"}=sprintf("HDR shadow correction improved the result but did not meet tolerance: worst %.1f%%, limit %.1f%%.",$best,$limit);
  $state->{"message"}.=". ".$state->{"hdr20_postcal_shadow_warning"};
 }
 if($shadow_fix_only) {
  my $trim_result=ref($shadow_result->{"trim"}) eq "HASH" ? $shadow_result->{"trim"} : {};
  $state->{"current_name"}="Tone Mapping Shadow Fix complete";
  $state->{"message"}=hdr20_postcal_standalone_summary($shadow_result);
  shadow_fix_progress($state,stage=>"done",standalone=>json_true(),
   result=>($shadow_result->{"status"}||""),
   trim_result=>($trim_result->{"status"}||""),
   summary=>$state->{"message"});
 }
 if($fine_tune_only) {
  $state->{"current_name"}="3D LUT fine tune complete";
  $state->{"message"}=$state->{"fine_tune"}{"summary"};
 }
 $state->{"message"}.=($state->{"message"} =~ /\.$/ ? " " : ". ").$gamut_note if($gamut_note ne "");
 $state->{"upload_retry_available"}=json_false();
 $state->{"completed_at"}=int(time()*1000);
 $state->{"elapsed_ms"}=$state->{"completed_at"}-(($state->{"started_at"}||$state->{"completed_at"})+0);
 $state->{"elapsed_ms"}=0 if($state->{"elapsed_ms"}<0);
 write_state($state);
 if($PGAC_LOADED) {
  eval {
   my $rid = (ref($config) eq 'HASH' ? $config->{'run_id'} : '') || PGAutoCalRun::current();
   if(defined($rid) && $rid ne '') {
    PGAutoCalRun::run_snapshot($rid, '3d-state.json', $state_file, 0);
    PGAutoCalRun::run_snapshot($rid, '3d-log.txt', '/tmp/meter_lg_3d_autocal.log', 0);
    PGAutoCalRun::run_stage($rid, '3d_generate', {
     ok            => (($state->{'status'}||'') eq 'complete') ? JSON::PP::true : JSON::PP::false,
     tv_message    => $state->{'message'} || '',
     worker_status => $state->{'status'} || '',
    });
    PGAutoCalRun::run_merge_manifest($rid, {
     emitted_lut => {
      lut_grid       => ($state->{'payload_lut_size'}||0)+0,
      lut_data_count => (($state->{'payload_lut_size'}||0)**3)*3,
      lut_bit_depth  => 12,
     },
     capability_profile => $state->{'capability_profile'},
    });
   }
   1;
  };
 }
 1;
} or do {
 my $err=$@ || "LG 3D LUT Auto Cal failed";
 $err=~s/[\r\n]+$//;
 $state->{"status"}=($err =~ /^cancelled$/i) ? "cancelled" : "error";
 $state->{"phase"}=$state->{"status"};
 $state->{"current_name"}=$state->{"status"} eq "cancelled" ? "LG 3D LUT Auto Cal cancelled" : "LG 3D LUT Auto Cal error";
 $state->{"message"}=$state->{"status"} eq "cancelled" ? "3D LUT Auto Cal stopped" : $err;
 $state->{"completed_at"}=int(time()*1000);
 $state->{"elapsed_ms"}=$state->{"completed_at"}-(($state->{"started_at"}||$state->{"completed_at"})+0);
 $state->{"elapsed_ms"}=0 if($state->{"elapsed_ms"}<0);
 my $retry_export=ref($state->{"export"}) eq "HASH" ? $state->{"export"} : {};
 my $can_retry=($state->{"status"} eq "error" && $upload_requested && !$fine_tune_only
  && !$state->{"terminal_commit_verified"}
  && -f ($retry_export->{"cube_path"}||"") && -f ($retry_export->{"payload_path"}||"")) ? 1 : 0;
 $state->{"upload_retry_available"}=json_bool($can_retry);
 $state->{"upload_retry_reason"}=$err if($can_retry && ($state->{"upload_retry_reason"}||"") eq "");
 # A generic dropped upload may strand CAL_START, but an accepted write with
 # unconfirmed CAL_END must never receive a fallback close from this worker's
 # separate API connection.
 if($upload_requested && !$config->{"fixture_mode"} && !lg_calibration_end_retry_forbidden($state)) {
  my $cleanup=api_json("POST","/api/lg/calibration-mode",{
   enabled => json_false(),
   picture_mode => $config->{"picture_mode"}||"",
   signal_mode => $config->{"signal_mode"}||"",
  },45);
  $state->{"calibration_mode_cleanup"}=$cleanup;
  log_line("terminal CAL_END cleanup: ".((ref($cleanup) eq "HASH") ? ($cleanup->{"message"}||$cleanup->{"status"}||"done") : "invalid response"));
  PGAutomationProcessing::restore_gamut($config,$state,\&api_json,\&log_line);
 } elsif($upload_requested && !$config->{"fixture_mode"}) {
  $state->{"calibration_mode_cleanup_skipped"}=json_true();
  $state->{"calibration_mode"}=json_true();
  log_line("terminal CAL_END cleanup skipped: accepted write has an unconfirmed same-socket CAL_END");
 }
 write_state($state);
 log_line($err);
 if($PGAC_LOADED) {
  eval {
   my $rid = (ref($config) eq 'HASH' ? $config->{'run_id'} : '') || PGAutoCalRun::current();
   if(defined($rid) && $rid ne '') {
    PGAutoCalRun::run_snapshot($rid, '3d-state.json', $state_file, 0);
    PGAutoCalRun::run_snapshot($rid, '3d-log.txt', '/tmp/meter_lg_3d_autocal.log', 0);
    PGAutoCalRun::run_stage($rid, '3d_generate', {
     ok            => JSON::PP::false,
     tv_message    => $state->{'message'} || '',
     worker_status => $state->{'status'} || 'error',
    });
   }
   1;
  };
 }
};
}
