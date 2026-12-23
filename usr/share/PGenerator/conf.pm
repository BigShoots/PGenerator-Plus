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
#     KMS HDMI Connector (display on or off)  #
###############################################
sub kms_hdmi_connector_exists (@) {
 my $dir=shift;
 $dir="/sys/class/drm" if(!defined $dir);
 opendir(my $dh,$dir) or return 0;
 my $found=grep { /^card\d+-HDMI/ } readdir($dh);
 closedir($dh);
 return $found ? 1 : 0;
}

###############################################
#           Get Conf Function                 #
###############################################
sub get_conf (@) {
 my $section=-1;
 my $ok = 0;
 my $string = "";
 # Check Distro
 $ok++ if(-f "/etc/BiasiLinux/system_info");
 $ok++ if(-f "/etc/BiasiLinux/packages.conf");
 $ok++ if(-f "/etc/BiasiLinux/boot_device.conf");
 $ok++ if(-f "/var/lib/BiasiLinux/PGenerator");
 $ok++ if(-f "/var/lib/BiasiLinux/linux");
 $ok++ if(-f "/usr/bin/pkg");
 $ok++ if(-f "/usr/bin/rcset");
 $ok++ if(-f "/usr/bin/bootloader");
 $ok++ if(-f "$proc_device_model");
 if($ok != 9 ) {
  print("\nOnly on Distro BiasiLinux with PGenerator installed can be executed this program!\n\n");
  exit(1);
 }
 # Check Device
 $ok=0;
 $device_model=&read_from_file($proc_device_model);
 if($device_model !~/Raspberry/) {
  print("\nOnly on Raspberry Device can be executed this program!\n\n");
  exit(1);
 }
 # Start for Raspberry Pi KMS platforms
 $is_rpi_kms_model=1 if($device_model =~/Raspberry Pi 4|Raspberry Pi Compute Module 4|Raspberry Pi 5|Raspberry Pi Compute Module 5|BCM2712/);
 $is_rpi_4=1 if($is_rpi_kms_model);
 if(-x $tvservice) {
  open(CMD_TVSERVICE,"$tvservice -s 2>/dev/stdout|");
  $is_kms=1 if((<CMD_TVSERVICE>) =~/when using the vc4-kms-v3d driver/);
  close(CMD_TVSERVICE);
  $tvservice_is_working=1 if($? == 0);
 }
 if(!$is_kms && (-e "/dev/dri/card0" || -e "/dev/dri/card1")) {
  open(CMD_MODETEST,"timeout 3 $modetest -c 2>/dev/null|");
  while(<CMD_MODETEST>) {
   if(/\s+connected\s+HDMI/) {
    $is_kms=1;
    last;
   }
  }
  close(CMD_MODETEST);
 }
 if(!$is_kms && -d "/sys/class/drm" && opendir(DRM_DIR,"/sys/class/drm")) {
  while(my $entry=readdir(DRM_DIR)) {
   next if($entry !~/^card\d+-HDMI/);
   my $status="/sys/class/drm/$entry/status";
   next if(!-f $status);
   my $drm_status=&read_from_file($status);
   $drm_status=~s/\r|\n|\0//g;
   $is_kms=1 if($drm_status eq "connected");
   last if($is_kms);
  }
  closedir(DRM_DIR);
 }
 # A TV that is off or still waking when PGenerator starts reports no connected
 # output. The driver is KMS all the same: leaving the flag at 0 skipped the
 # saved display mode, the connector properties and the HDR metadata for the
 # whole session, and the picture came up in the TV's preferred 4K60.
 $is_kms=1 if(!$is_kms && $is_rpi_kms_model && &kms_hdmi_connector_exists());
 $device_model.=" (KMS)" if($is_rpi_kms_model && $is_kms);
 # End for Raspberry Pi KMS platforms
 &get_pgenerator_conf();
 &sync_pattern_bits_default();
}

###############################################
#     Sync Pattern Bit-Depth Function         #
###############################################
sub sync_pattern_bits_default (@) {
 my $conf_bits=int($pgenerator_conf{"max_bpc"} || 8);
 # Standard Dolby Vision uses the 8-bit RGB tunnel, so BITS remains 8 even
 # though its shader consumes 12-bit source codes via SOURCE_MAX=4095.
 # Dedicated WebUI and Calman paths declare that source precision separately.
 #
 # Test all three DV flags, not dv_status alone. Every other "is DV active"
 # check in the tree (legacy_external_dv_active in daemon.pm, the transport
 # guards in command.pm, idle_pattern_text in pattern.pm) treats is_ll_dovi and
 # is_std_dovi as DV on their own. Keying only on dv_status left $bits_default
 # at max_bpc for a session signalled through the transport flags, so any
 # consumer that falls back to it -- a pattern with no explicit BITS -- got a
 # 10 or 12 bpc tunnel under DV. webui_pattern_effective_bits() returns 8 for
 # dv unconditionally; this is the same contract at the source.
 if(int($pgenerator_conf{"dv_status"} || 0) == 1
    || int($pgenerator_conf{"is_ll_dovi"} || 0) == 1
    || int($pgenerator_conf{"is_std_dovi"} || 0) == 1) {
  # Low-latency DV draws YCbCr 4:2:2 from the 10-bit framebuffer: 8-bit codes
  # would round every patch to 8 bit (940 -> 943). Only the standard tunnel
  # needs 8.
  if(int($pgenerator_conf{"is_ll_dovi"} || 0) == 1 && int($pgenerator_conf{"is_std_dovi"} || 0) != 1) {
   $bits_default=10;
   return;
  }
  $bits_default=8;
  return;
 }
 $bits_default=$conf_bits if($conf_bits == 8 || $conf_bits == 10 || $conf_bits == 12);
}

###############################################
#       Get PGenerator Conf Function          #
###############################################
sub get_pgenerator_conf(@) {
 open(CONF,"$pattern_conf");
 while(<CONF>) {
  $_=~s/\r|\n//g;
  next if($_=~/^#/ || $_ eq "");
  $_=~s/^\s//g;
  $pgenerator_conf{$1}=$2 if($_=~/(.*)=(.*)/);
 }
 close(CONF);
}

###############################################
#        Get Conf Pattern Function            #
###############################################
# Returns undef when the template name is refused.
sub get_conf_pattern (@) {
 my $pattern = shift;
 my $type = shift // "";
 my $str = "";
 my $val = "";
 return undef if(!&pattern_template_name_ok($pattern));
 open(my $pfh,"<","$pattern_templates/$pattern") or return "";
 while(<$pfh>) {
  $str.=$_;
  if($_=~/^\Q$type\E=(.*)/) {
   chomp($val=$1);
   close($pfh);
   return $val;
  }
 }
 close($pfh);
 chomp($str);
 return $str;
}

###############################################
#        Set Conf Pattern Function            #
###############################################
# Returns "" when written, otherwise a reason for the client.
sub set_conf_pattern (@) {
 my $pattern = shift;
 my $type = shift // "";
 my $val = shift;
 return "Refused: not a template name" if(!&pattern_template_name_ok($pattern));
 my $pattern_dir=$pattern_templates;
 $pattern_dir="$var_dir/running/tmp" if($type eq "TEMPLATERAMDISK");
 my $str = '';
 $val=~s/\r\n?/\n/g if(defined($val));
 if($type eq "TESTCMD") {
  copy("$pattern_dir/$pattern","$command_file");
  return "";
 }
 if($type !~/^TEMPLATE/) {
  if(open(my $pfh,"<","$pattern_dir/$pattern")) {
   while(<$pfh>) {
    next if($_=~/^\Q$type\E=(.*)/ || $_=~/^END=1/);
    $str.=$_;
   }
   close($pfh);
  }
 }
 # Start Patch for HCFR
 if($pattern eq "HCFR") {
  $val=~/(.*)(DRAW=.*)(DRAW=.*)/s;
  $val="$1$3\n$2";
  $val=~s/BG=-1,-1,-1/BG=DYNAMIC/;
  $val=~s/(BG=DYNAMIC.*)BG=DYNAMIC/\1BG=-1,-1,-1/s;
  chomp($val);
 }
 # End Patch for HCFR
 open(my $out,">","$pattern_dir/$pattern.tmp") or return "Template not written";
 print $out "$type=" if($type !~/^TEMPLATE/);
 print $out "$val\n";
 print $out "$str";
 print $out "END=1\n" if($type !~/^TEMPLATE/);
 close($out);
 rename("$pattern_dir/$pattern.tmp","$pattern_dir/$pattern");
 return "";
}

return 1;
