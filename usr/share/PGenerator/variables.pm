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
#                Variables                    #
###############################################
$pwd = getcwd;
$program_name="/usr/sbin/PGeneratord.pl";
$pid_file="/var/run/PGenerator/PGeneratord.pl.pid";

$debug="file";
$log_file="/tmp/pgenerator_debug.log";
$calman_patch_log="/var/log/PGenerator/calman-patches.log";

$none="None";

@list_info_cmd=("GET_DMESG","GET_EDID_INFO","GET_PGENERATOR_CONF_ALL","GET_MODES_AVAILABLE","GET_MODE","GET_DISCOVERABLE","GET_DEVICE_MODEL","GET_CPU_INFO","GET_CPU_HARDWARE","GET_CPU_REVISION","GET_CPU_SERIAL","GET_STATS","GET_PGENERATOR_IS_EXECUTED","GET_CORE_VOLTAGE","GET_SCALING_GOVERNOR_CUR_FREQ","GET_SCALING_GOVERNOR","GET_SCALING_GOVERNOR_AVAILABLE","GET_PGENERATOR_VERSION","GET_ALL_IPMAC","GET_HDMI_INFO","GET_REFRESH","GET_OUTPUT_RANGE","GET_RESOLUTION","GET_GPU_MEMORY","GET_FREE_DISK","GET_TEMPERATURE","GET_CPU","GET_HOSTNAME","GET_WIFI_NET","GET_WIFI_NET_CONFIGURED","GET_UP_FROM","GET_LA","GET_FREE_MEM","GET_IP_MAC_ALL","GET_WIFI_STATUS","GET_CEA_DMT_AVAILABLE","GET_CEA_DMT","GET_DTOVERLAY","GET_BOOT_CONFIG");

$scaling_file="/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor";
$scaling_available_file="/sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors";
$scaling_freq_file="/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq";
$temperature_file="/sys/class/thermal/thermal_zone0/temp";
$mem_info_file="/proc/meminfo";
$arp_file="/proc/net/arp";
$rcPGenerator_default_file="/etc/default/rcPGenerator";
$cpu_file="/proc/cpuinfo";
$proc_device_model="/proc/device-tree/model";
$wifi_conf="/etc/wpa_supplicant/wpa_supplicant.conf";
$hostapd_conf="/etc/hostapd/hostapd.conf";
$hostapd_init="/etc/init.d/hostapd";
$uptime_file="/proc/uptime";
$load_avg_file="/proc/loadavg";
$dir_wpa="/var/run/wpa_supplicant";
$hostname_file="/etc/hostname";

sub pg_device_model(@) {
 my $model=$device_model || "";
 if($model eq "" && -f $proc_device_model) {
  if(open(my $fh,"<",$proc_device_model)) {
   local $/;
   $model=<$fh>;
   close($fh);
   $model=~s/\0|\r|\n//g;
  }
 }
 return $model;
}

sub pg_is_pi4_family(@) {
 return (&pg_device_model() =~/Raspberry Pi 4|Raspberry Pi 400|Raspberry Pi Compute Module 4/) ? 1 : 0;
}

# Dolby Vision transports:
#  standard - sink-led DV: metadata embedded in an RGB 8-bit tunnel; the
#             display parses the tunnel itself. Requires full sink-led DV
#             support in the TV.
#  lldv     - RETIRED. Low-latency (source-led) DV: PQ-encoded YCbCr 4:2:2
#             12-bit with the LL bit set in the Dolby VSIF. The Pi renderer
#             has no EGL config for that surface and dies at startup, so
#             pg_dv_transport_mode() below collapses it to standard.
sub pg_dv_transport_mode(@) {
 # The first transport name among the arguments: "lldv" (Low Latency DoVi,
 # source-led, 12 bpc YCbCr 4:2:2 with the LL bit in the Dolby VSIF) or
 # "standard" (sink-led, RGB tunnel). Anything else is skipped, so callers can
 # pass a request value, then the conf value. LLDV was retired while its 12 bpc
 # config made the Pi 4 renderer ask for a 16F EGL surface that Mesa does not
 # offer; the renderer now draws LLDV into the 10-bit surface and lets the HDMI
 # output carry 12 bpc.
 foreach my $candidate (@_) {
  next if(!defined $candidate || $candidate eq "");
  return "lldv" if(lc($candidate) eq "lldv");
  return "standard" if(lc($candidate) eq "standard");
 }
 # No transport named: the persisted one.
 return "lldv" if(lc($pgenerator_conf{"dv_transport"} || "") eq "lldv");
 return "standard";
}

sub pg_dv_transport_ll_flag(@) {
 return (&pg_dv_transport_mode(@_) eq "lldv") ? "1" : "0";
}

sub pg_dv_transport_std_flag(@) {
 return (&pg_dv_transport_mode(@_) eq "lldv") ? "0" : "1";
}

sub pg_dv_transport_interface(@) {
 return (&pg_dv_transport_mode(@_) eq "lldv") ? "1" : "0";
}

sub pg_dv_transport_color_format(@) {
 return (&pg_dv_transport_mode(@_) eq "lldv") ? "2" : "0";
}

# Standard DV tunnels full-range RGB. LLDV is YCbCr 4:2:2 and is signalled as
# limited range: with full range in the AVI infoframe an LG sink ignores the
# low-latency Dolby VSIF and shows a green-tinted SDR picture.
sub pg_dv_transport_quant_range(@) {
 return (&pg_dv_transport_mode(@_) eq "lldv") ? "1" : "2";
}

# A video= cmdline mode (type "userdef") can repeat an EDID timing with the
# opposite sync polarity: the image's 1920x1080M@60 is -hsync/-vsync while
# CEA 1080p60 is +/+. The kernel matches no VIC for it, sends VIC 0 with a
# full-range AVI, and Dolby Vision sinks stay in SDR with a green picture.
# Given modetest output, map each such userdef mode index to the EDID mode
# with the same resolution, timing, clock and scan type. A userdef mode with
# no twin (e.g. a display without EDID) is not listed and stays usable.
sub pg_mode_userdef_twins(@) {
 my ($text)=@_;
 my (%edid,%userdef);
 foreach my $line (split(/\n/,defined($text) ? $text : "")) {
  next if($line !~/^\s*#(\d+)\s+(\d+x\d+i?)\s+[\d.]+\s+(\d+(?:\s+\d+){7})\s+(\d+)\s+flags:\s*([^;]*);\s*type:\s*(.*)$/);
  my ($idx,$res,$timing,$clock,$flags,$type)=($1,$2,$3,$4,$5,$6);
  my $sig=join(" ",$res,split(" ",$timing),$clock,($flags=~/interlace/ ? "i" : "p"));
  if($type=~/userdef/) {
   $userdef{$idx}=$sig;
  } else {
   $edid{$sig}=$idx if(!defined $edid{$sig});
  }
 }
 my %twin;
 foreach my $idx (keys %userdef) {
  $twin{$idx}=$edid{$userdef{$idx}} if(defined $edid{$userdef{$idx}});
 }
 return \%twin;
}

sub pg_dv_transport_max_bpc(@) {
 return "12" if(&pg_dv_transport_mode(@_) eq "lldv");
 # Standard Dolby Vision is tunnelled in 8-bit RGB by definition, so the link
 # is always 8 bpc whatever bit depth was requested or saved. A deeper link
 # adds nothing to the tunnel and 10-bit RGB at 4K60 exceeds the HDMI clock
 # the Pi can drive.
 return "8";
}

sub pg_dv_standard_interface(@) {
 return &pg_dv_transport_interface("standard");
}

sub pg_dv_standard_ll_flag(@) {
 return &pg_dv_transport_ll_flag("standard");
}


$not_connected="Disconnected";
$no_info_available="No info available";

sub pg_find_executable(@) {
 foreach my $candidate (@_) {
  return $candidate if(defined $candidate && $candidate ne "" && -x $candidate);
 }
 return defined $_[0] ? $_[0] : "";
}

$wpa_cli=&pg_find_executable("/usr/bin/wpa_cli","/usr/sbin/wpa_cli");
$wpa_passphrase=&pg_find_executable("/usr/bin/wpa_passphrase","/usr/sbin/wpa_passphrase");
$wpa_supplicant=&pg_find_executable("/usr/sbin/wpa_supplicant","/usr/bin/wpa_supplicant");
$dhclient=&pg_find_executable("/usr/sbin/dhclient","/sbin/dhclient","/usr/bin/dhclient","/bin/dhclient");
$dhcpcd=&pg_find_executable("/usr/sbin/dhcpcd","/sbin/dhcpcd","/usr/bin/dhcpcd","/bin/dhcpcd");
$udhcpc=&pg_find_executable("/usr/sbin/udhcpc","/sbin/udhcpc","/usr/bin/udhcpc","/bin/udhcpc");
$ip=&pg_find_executable("/sbin/ip","/usr/sbin/ip","/bin/ip","/usr/bin/ip");
$ifconfig=&pg_find_executable("/sbin/ifconfig","/usr/sbin/ifconfig","/bin/ifconfig","/usr/bin/ifconfig");
$iw=&pg_find_executable("/usr/sbin/iw","/sbin/iw","/usr/bin/iw");
$rfkill=&pg_find_executable("/usr/sbin/rfkill","/sbin/rfkill","/usr/bin/rfkill");
$hostapd_bin=&pg_find_executable("/usr/sbin/hostapd","/sbin/hostapd","/usr/bin/hostapd");
$dnsmasq_bin=&pg_find_executable("/usr/sbin/dnsmasq","/sbin/dnsmasq","/usr/bin/dnsmasq");
$systemctl=&pg_find_executable("/bin/systemctl","/usr/bin/systemctl");
$service_cmd=&pg_find_executable("/sbin/service","/usr/sbin/service","/usr/bin/service");
$bluetoothctl=&pg_find_executable("/usr/bin/bluetoothctl","/usr/sbin/bluetoothctl");
$hciconfig=&pg_find_executable("/usr/bin/hciconfig","/usr/sbin/hciconfig");
$hcitool=&pg_find_executable("/usr/bin/hcitool","/usr/sbin/hcitool");
$vcgencmd="/opt/vc/bin/vcgencmd";
$vcgencmd="/usr/bin/vcgencmd" if(-x "/usr/bin/vcgencmd");
$tar="/bin/tar";
$file_command="/usr/bin/file";
$setsid="/usr/bin/setsid";
$unzip="/usr/bin/unzip";
$tvservice="/opt/vc/bin/tvservice";
$tvservice="/usr/bin/tvservice" if(-x "/usr/bin/tvservice");
$modetest="/usr/bin/modetest -M vc4";
$edidparser="/usr/bin/edid-decode";
$init_hdmi_command="$tvservice -e";
$df="/bin/df";
$convert="/usr/bin/convert";
$sync="/bin/sync";
$reboot="/sbin/reboot";
$halt="/sbin/poweroff";
$halt="/sbin/halt" if(!-x $halt);
$timeout="/bin/timeout";
$iptables="/sbin/iptables";
$pkg="/usr/bin/pkg";
$passwd="/usr/bin/passwd";
$perl="/usr/bin/perl";
$dmesg="/bin/dmesg";
$identify="identify -ping -format '%w %h'";

$boot_loader_bin="/usr/bin/bootloader";
$bootloader_config_file="config.txt";
$bootloader_file="/boot/loader/boot_dir/$bootloader_config_file";
$bootloader_file="/boot/firmware/$bootloader_config_file" if(!-f $bootloader_file && -f "/boot/firmware/$bootloader_config_file");

$pg_cmd_env="PG_CMD";

$sleep_info=5;

$distro_programs_info="/var/lib/BiasiLinux";

$socat_program="/usr/bin/socat";
$socat_device_options="b921600,icrnl=0,icanon=0,echo=0";

$serial_program_name="/usr/bin/PGenerator_serial.pl";

$serial_name="ttyAMA";

# Root helper: no "sudo -E" (sudoers grants no SETENV). The base64 request
# is piped to it; see pg_root_helper_shell() in command.pm.
$sudo_cmd="sudo /usr/bin/PGenerator_cmd.pl --pg-cmd-stdin";

$ENV{LD_LIBRARY_PATH}="/usr/lib:/opt/vc/lib" if(-e "/dev/dri/card0");

$eth_interface="eth0";
$bt_interface="bnep";
$hci_interface="hci0";
$wlan_interface="wlan0";

$img_width=128;
$img_height=72;

$status="Alive";

$port_server_calman=2100;
$port_resolve=20002;
$port_rpc=2101;
$port_rpc_discovery=3529;
$port_rpc_response=3530;

$w_s=1920;
$h_s=1080;

# START PI4 VARIABLES
$hdmi_1="HDMI-A-1";
$hdmi_2="HDMI-A-2";
$edid_prefix="/sys/devices/platform/gpu/drm";
# END PI4 VARIABLES

$is_rpi_4=0;
$is_rpi_kms_model=0;
$is_kms=0;
$tvservice_is_working=0;

$var_dir="/var/lib/PGenerator/";
$pattern_templates="$var_dir/tmp";
$pattern_video="$var_dir/video";
$pattern_images="$var_dir/images";
$pattern_frames="$var_dir/frames";
$video_dir="$var_dir/video";

$pattern_dynamic="PatternDynamic";
$pattern_profile="MeterProfile";
$pattern_position="MeterPosition";
$pattern_screensaver="ScreenSaver";
$pattern_start="PatternStart";
$pattern_calman1="CalmanCustomPattern1";
$pattern_calman2="CalmanCustomPattern2";
$pattern_calman3="CalmanCustomPattern3";
$pattern_calman4="CalmanCustomPattern4";

$upload_tmp_dir="/tmp";

$close_command="QUIT";
$rgb_triplet_command="RGB";
$functions_command="FUNCTIONS";
$video_command="VIDEO";
$save_images_command="SAVEIMAGES";
$get_patternimages_list_command="GETPATTERNIMAGESLIST";
$get_pattern_image_command="GETPATTERNIMAGE";
$get_file_list_command="GETFILELIST";
$upload_file_command="UPLOAD_FILE";
$delete_file_command="DELETE";
$test_template_command="TESTTEMPLATE";
$test_template_ramdisk_command="TESTTEMPLATERAMDISK";
$test_pattern_command="TESTPATTERN";
$pgenerator_executed_command="PGENERATORISEXECUTED";
$restart_pgenerator_command="RESTARTPGENERATOR";
$cmd_pgenerator_command="CMD";
$status_command="GETSTATUS";

$split_images_string=",,,,";

$bg_default="0,0,0";
$res_default="100";
$bits_default=8;
$draw_default="RECTANGLE";
$rgb_default="16,16,16";
$dim_default="640,360";
$position_default="-1,-1";
$text_default="No Text";
$frame_default="1";

$max_x=1920;
$max_y=1080;

$separator=";";


$timeout_client=5;

$osname=$Config{osname};
$archname=$Config{archname};

$is_alive_command="IS_ALIVE";

$get_conf_command="GETCONF";
$set_conf_command="SETCONF";

$banner="**** Device Pattern [$version] ****";

$pattern_generator="/usr/sbin/PGeneratord";

$ok_response="OK";
$error_response="ERR";
$alive_response="ALIVE";
$end_cmd_string="\cB\r";
$end_cmd_string_calman="\x03";
$start_cmd_string_calman="\x02";
$ack_cmd_string="\x06";

$calman_special_pattern{$start_cmd_string_calman."RGB_B:0020,0020,0020,0000"}=$pattern_calman1;
$calman_special_pattern{$start_cmd_string_calman."RGB_B:1000,1000,1000,1020"}=$pattern_calman2;
$calman_special_pattern{$start_cmd_string_calman."RGB_S:0940,0940,0940,018"}=$pattern_calman3;
$calman_special_pattern{$start_cmd_string_calman."RGB_S:0064,0064,0064,018"}=$pattern_calman4;

$calman_apl=18;
$calman_apl_enabled=0;
$calman_bg="0,0,0";
$calman_settings_dirty=0;
$calman_win_size=10;
$calman_explicit_max_bpc=0;
$calman_last_pattern_kind="";
$calman_last_pattern_type="";
$calman_last_pattern_cmd="";
$calman_replaying_last_pattern=0;
$calibration_client_ip="";
$calibration_client_software="";

$pattern_plugins="$var_dir/plugins";
$plugin_archive_file="PGenerator-plugin-.*.tar.gz";
$plugin_conf_file="plugin.conf";
$plugin_dir="$upload_tmp_dir/PGenerator-plugin";
$plugin_permitted{"c93dca84b1678a06664954a9ab8c2596"}=1;

$command_file="$var_dir/running/operations.txt";

$info_dir="$var_dir/running/info";

$pattern_stop_command="EXIT";

$sendkey_program="extra_software/WinSendKeys/WinSendKeys.exe";

$client_dir="ClientFunctions";

$pattern_conf_dir="/etc/PGenerator";
$pattern_conf="/etc/PGenerator/PGenerator.conf";

$lut_file="/etc/PGenerator/lut.txt";

$pand_default_file="/etc/default/pand";
$rcPGenerator_dhcpd_default_file="/etc/dhcp/dhcpd.conf.rcPGenerator";
$dhcpd_file="/etc/dhcp/dhcpd.conf";

$discoverable_disabled_file="$pattern_conf_dir/DISCOVERABLE.disabled";
$port_discovery_devicecontrol=1977;
$port_discovery_lightspace=20123;
$reply_discovery_devicecontrol="I am a PGenerator";
$message_discovery_devicecontrol="Who is a PGenerator";

$requested_by_default="EVAL_pattern";

$distro_name="BiasiLinux";
$distro_conf="/etc/$distro_name/packages.conf";

$bash_program_name="/usr/bin/PGenerator_bash.pl";
$bash_action{1}="bash_subscribe";
$bash_action{2}="bash_update";
$bash_action{3}="bash_change_password";
$bash_action{4}="bash_reboot";
$bash_action{5}="bash_shutdown";
$bash_action{6}="exit";

share(%info);

share($w_s);
share($h_s);

share($hdmi_info);
share($preferred_mode);
share(%pgenerator_conf);

share($program_video_to_kill);

share($last_pattern_requested_by);

share($doing_wifi_scan);

share($calman_apl);
share($calman_apl_enabled);
share($calman_settings_dirty);
share($calman_win_size);
share($calman_explicit_max_bpc);
share($calman_last_pattern_kind);
share($calman_last_pattern_type);
share($calman_last_pattern_cmd);
share($calman_replaying_last_pattern);
share($calibration_client_ip);
share($calibration_client_software);
# Signal-range ownership (command.pm apply_source_rgb_quant_range). The WebUI
# serves requests from a pool of worker threads; without share() each worker
# keeps its own copy of the "preferred" range, so a pattern request that omits
# transport_signal_range and lands on a worker that handled an OLDER config
# POST re-applies that stale range to the conf and restarts the renderer
# mid-series (observed 2026-09-05: Full<->Limited flip on every mode switch).
share($webui_rgb_quant_range_preferred);
share($rgb_quant_range_source);
share($external_rgb_quant_range_active);
$webui_rgb_quant_range_preferred="";
$rgb_quant_range_source="";
$external_rgb_quant_range_active=0;
share(%rpc_client);
share(%hcfr_client);

# threads::shared: share() must see an empty scalar first. Assigning a value
# (especially 0) before share() leaves the variable unshared — lock() then
# dies with "lock can only be used on shared values" and Resolve Connect
# never queues (DisplayCAL stays on "Waiting for connection").
share($resolve_request_ip);
share($resolve_request_port);
$resolve_request_ip="";
$resolve_request_port="";
# Set by WebUI/API disconnect (or reconnect) so the Resolve session loop
# can abort a blocking read and close the TCP socket. DisplayCAL has no
# protocol-level bye — only TCP FIN/close re-arms its listener.
share($resolve_disconnect_request);
$resolve_disconnect_request=0;
# Last pattern received over the Resolve protocol (raw, pre-override):
# "r,g,b;bgr,bgg,bgb;x,y,cx,cy;bits". Lets the WebUI redraw the live patch
# immediately when the Resolve card knobs (force-center / size override)
# change, instead of waiting for the calibration software's next message.
share($resolve_last_pattern);
$resolve_last_pattern="";

$webui_info_cache="";
$webui_info_cache_time=0;

return 1;
