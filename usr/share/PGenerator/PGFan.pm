package PGFan;

# Fan setting: Off, or the CPU temperature at which the fan starts.
#
# The setting lives in one marked block at the end of the boot config, with a
# [pi4] and a [pi5] section so the same card works in either board:
#   Pi 4: dtoverlay=gpio-fan (a fan with its control wire on a GPIO, 14 for
#         the Raspberry Pi 4 Case Fan), started at the chosen temperature.
#   Pi 5: the fan header's four speed steps (dtparam=fan_temp0..3).
# "Off" is a start temperature above the 110 C shutdown point: the driver
# stays loaded and keeps the fan stopped, and nothing ever starts it.
#
# The same temperatures are the kernel's thermal trip points, which can be
# written while running, so a change normally applies without a reboot.
#
# Everything here is text in, text out (or a directory to read), so it can be
# tested without an appliance. The root helper writes; the Web UI reads.

use strict;
use warnings;

our $OFF_MC=120000;
our $OFF_FROM_MC=110000;
our $DEFAULT_PIN=14;
our @TEMPS=(40,45,50,55,60,65,70,75,80);
our $BLOCK_BEGIN="# PGenerator+ fan setting: managed by the Web UI (System > Fan)";
our $BLOCK_END="# PGenerator+ fan setting end";
# The comment the 2.16.4 migration adds when it has to append its own section.
our $MIGRATION_COMMENT="# PGenerator+ Pi 4 case fan: on above 60 C";
# Fan overlays this setting does not drive; a config naming one is left alone.
our $OTHER_FAN_OVERLAYS=qr/^(?:pwm-gpio-fan|i2c-fan|rpi-poe|rpi-poe-plus)$/;

sub board_kind {
 my $model=shift;
 $model="" if(!defined $model);
 $model=~s/\0//g;
 return "pi5" if($model=~/Raspberry Pi 5|Raspberry Pi 500|Compute Module 5|BCM2712/);
 return "pi4";
}

sub default_temp {
 my $kind=shift;
 return (defined $kind && $kind eq "pi5") ? 50 : 60;
}

sub setting_ok {
 my $setting=shift;
 return 0 if(!defined $setting);
 return 1 if($setting eq "off");
 return 0 if($setting!~/^\d{2}$/);
 return ($setting >= 30 && $setting <= 90) ? 1 : 0;
}

sub pin_ok {
 my $pin=shift;
 return (defined $pin && $pin=~/^\d{1,2}$/ && $pin >= 2 && $pin <= 27) ? 1 : 0;
}

# Millicelsius start temperatures, one per speed step of the board's fan.
# The Pi 5 has four steps (defaults 50 / 60 / 67.5 / 75 C): the first is the
# setting, and the faster ones keep their default unless the setting reaches
# them, in which case they follow 5 C apart.
sub trip_temps_mc {
 my ($kind,$setting)=@_;
 return () if(!&setting_ok($setting));
 my $steps=(defined $kind && $kind eq "pi5") ? 4 : 1;
 return (($OFF_MC) x $steps) if($setting eq "off");
 my $t=$setting*1000;
 return ($t) if($steps == 1);
 my @defaults=(50000,60000,67500,75000);
 my @out=($t);
 for my $i (1..3) {
  my $min=$t+5000*$i;
  push @out,($defaults[$i] > $min ? $defaults[$i] : $min);
 }
 return @out;
}

sub _setting_from_mc {
 my $mc=shift;
 return "off" if($mc >= $OFF_FROM_MC);
 return int($mc/1000+0.5);
}

# Which boards a line applies to, from the [section] headers above it.
sub _section_scope {
 my ($scope,$header)=@_;
 my $name=lc($header);
 return {pi4=>1,pi5=>1} if($name eq "all");
 return {pi4=>0,pi5=>0} if($name eq "none");
 return {pi4=>1,pi5=>0} if($name=~/^(?:pi4|pi400|cm4|cm4s)$/);
 return {pi4=>0,pi5=>1} if($name=~/^(?:pi5|pi500|cm5)$/);
 return {pi4=>0,pi5=>0} if($name=~/^(?:pi[0-9]\w*|cm[0-9]\w*)$/);
 return $scope;   # HDMI:, EDID=, gpio, board-type and similar: combined, not replaced
}

sub _split_lines {
 my $content=shift;
 $content="" if(!defined $content);
 my $eol=($content=~/\r\n/) ? "\r\n" : "\n";
 my @lines=split(/\r?\n/,$content,-1);
 pop @lines if(@lines && $lines[-1] eq "");
 return ($eol,@lines);
}

# What the boot config asks for, per board:
#   pi4 => { state => temp|off|none|other, temp, pin, overlay }
#   pi5 => { state => temp|off|default,    temp }
#   managed => 1 when the Web UI's block is present
sub parse_boot_config {
 my $content=shift;
 my (undef,@lines)=&_split_lines($content);
 my %out=(managed=>0,
  pi4=>{state=>"none",temp=>undef,pin=>$DEFAULT_PIN,overlay=>""},
  pi5=>{state=>"default",temp=>&default_temp("pi5")});
 my $scope={pi4=>1,pi5=>1};
 foreach my $line (@lines) {
  $out{managed}=1 if($line eq $BLOCK_BEGIN);
  next if($line=~/^\s*(?:#|$)/);
  if($line=~/^\s*\[([^\]]+)\]\s*$/) { $scope=&_section_scope($scope,$1); next; }
  if($line=~/^\s*dtoverlay=([^,\s]+)(?:,(\S*))?\s*$/) {
   my ($name,$params)=($1,defined $2 ? $2 : "");
   next if(!$scope->{pi4});
   if($name eq "gpio-fan") {
    next if($out{pi4}{state} eq "other");
    my ($mc,$pin)=(55000,12);   # the overlay's own defaults
    foreach my $param (split(/,/,$params)) {
     $mc=$1 if($param=~/^temp=(\d+)$/);
     $pin=$1 if($param=~/^gpiopin=(\d+)$/);
    }
    my $setting=&_setting_from_mc($mc);
    $out{pi4}={state=>($setting eq "off" ? "off" : "temp"),
     temp=>($setting eq "off" ? undef : $setting),pin=>$pin,overlay=>"gpio-fan"};
   } elsif($name=~$OTHER_FAN_OVERLAYS) {
    $out{pi4}={state=>"other",temp=>undef,pin=>$DEFAULT_PIN,overlay=>$name};
   }
   next;
  }
  if($line=~/^\s*dtparam=(\S+)\s*$/ && $scope->{pi5}) {
   foreach my $param (split(/,/,$1)) {
    next if($param!~/^fan_temp0=(\d+)$/);
    my $setting=&_setting_from_mc($1);
    $out{pi5}={state=>($setting eq "off" ? "off" : "temp"),
     temp=>($setting eq "off" ? undef : $setting)};
   }
  }
 }
 return \%out;
}

# The setting a board's card shows: "off", a temperature, "none" (Pi 4 with
# no fan line: nothing drives the pin) or "other" (another fan overlay).
sub configured_setting {
 my ($parsed,$kind)=@_;
 my $board=$parsed->{(defined $kind && $kind eq "pi5") ? "pi5" : "pi4"};
 return "off" if($board->{state} eq "off");
 return $board->{temp} if($board->{state} eq "temp" || $board->{state} eq "default");
 return $board->{state};
}

sub managed_block_lines {
 my ($setting,$pin,$with_pi4)=@_;
 my @block=($BLOCK_BEGIN,"[all]");
 if($with_pi4) {
  my ($mc)=&trip_temps_mc("pi4",$setting);
  push @block,"[pi4]","dtoverlay=gpio-fan,gpiopin=$pin,temp=$mc";
 }
 my @mc=&trip_temps_mc("pi5",$setting);
 push @block,"[pi5]";
 push @block,"dtparam=fan_temp$_=$mc[$_]" for (0..3);
 push @block,"[all]",$BLOCK_END;
 return @block;
}

# Returns the boot config with the fan setting replaced, or undef when the
# setting is not valid. Earlier fan lines this setting owns are removed
# wherever they are (the migration's line, a hand-written gpio-fan line,
# fan_temp parameters); every other line is kept as it was. $pin overrides
# the GPIO; without it the pin of an existing gpio-fan line is kept.
sub rewrite_boot_config {
 my ($content,$setting,$pin)=@_;
 return undef if(!&setting_ok($setting));
 return undef if(defined $pin && $pin ne "" && !&pin_ok($pin));
 my $parsed=&parse_boot_config($content);
 my $other=($parsed->{pi4}{state} eq "other") ? 1 : 0;
 if(!defined $pin || $pin eq "") {
  $pin=($parsed->{pi4}{overlay} eq "gpio-fan" && &pin_ok($parsed->{pi4}{pin}))
   ? $parsed->{pi4}{pin} : $DEFAULT_PIN;
 }
 my ($eol,@lines)=&_split_lines($content);
 my @keep;
 my $in_block=0;
 my $has_end=grep { $_ eq $BLOCK_END } @lines;
 foreach my $line (@lines) {
  if($line eq $BLOCK_BEGIN) { $in_block=1 if($has_end); next; }
  if($in_block) { $in_block=0 if($line eq $BLOCK_END); next; }
  next if($line eq $BLOCK_END || $line eq $MIGRATION_COMMENT);
  next if($line=~/^\s*dtoverlay=gpio-fan(?:,\S*)?\s*$/);
  if($line=~/^(\s*dtparam=)(\S+)\s*$/) {
   my ($head,$params)=($1,$2);
   my @rest=grep { $_ !~ /^fan_temp[0-3]=\d+$/ } split(/,/,$params);
   next if(!@rest);
   $line=$head.join(",",@rest);
  }
  push @keep,$line;
 }
 pop @keep while(@keep && $keep[-1]=~/^\s*$/);
 push @keep,"" if(@keep);
 push @keep,&managed_block_lines($setting,$pin,$other ? 0 : 1);
 return join($eol,@keep).$eol;
}

sub _read_first_line {
 my $file=shift;
 open(my $fh,"<",$file) or return undef;
 my $line=<$fh>;
 close($fh);
 return undef if(!defined $line);
 $line=~s/\s+\z//;
 return $line;
}

# Indexes of the fan ("active") trip points of a thermal zone, lowest first.
sub active_trip_indexes {
 my $zone=shift;
 my @indexes;
 foreach my $file (glob("$zone/trip_point_*_type")) {
  next if($file!~/trip_point_(\d+)_type$/);
  my $index=$1;
  my $type=&_read_first_line($file);
  push @indexes,$index if(defined $type && $type eq "active");
 }
 return sort { $a <=> $b } @indexes;
}

sub live_trip_temps_mc {
 my $zone=shift;
 my @temps;
 foreach my $index (&active_trip_indexes($zone)) {
  my $mc=&_read_first_line("$zone/trip_point_${index}_temp");
  return () if(!defined $mc || $mc!~/^-?\d+$/);
  push @temps,$mc+0;
 }
 return @temps;
}

sub _temps_equal {
 my ($x,$y)=@_;
 return 0 if(!@{$x} || @{$x} != @{$y});
 for my $i (0..$#{$x}) { return 0 if($x->[$i] != $y->[$i]); }
 return 1;
}

# 1 when the running kernel's fan steps match the setting.
sub live_matches {
 my ($zone,$kind,$setting)=@_;
 my @want=&trip_temps_mc($kind,$setting);
 my @now=&live_trip_temps_mc($zone);
 return &_temps_equal(\@want,\@now);
}

# Write the setting to the running kernel's trip points. Returns 1 only when
# the zone has exactly the fan steps this board should have and every one
# read back as written; anything else means "applies at the next boot".
sub apply_live {
 my ($zone,$kind,$setting)=@_;
 my @want=&trip_temps_mc($kind,$setting);
 my @indexes=&active_trip_indexes($zone);
 return 0 if(!@want || @indexes != @want);
 for my $i (0..$#want) {
  my $file="$zone/trip_point_$indexes[$i]_temp";
  open(my $fh,">",$file) or return 0;
  my $ok=(print $fh "$want[$i]\n") ? 1 : 0;
  $ok=0 if(!close($fh));
  return 0 if(!$ok);
 }
 return &live_matches($zone,$kind,$setting);
}

# What the fan is doing now: { cpu_mc, present, type, state, max_state, rpm }.
# $thermal is /sys/class/thermal; $rpm_glob finds a tachometer input.
sub live_status {
 my ($thermal,$rpm_glob)=@_;
 my %out=(cpu_mc=>undef,present=>0,type=>"",state=>undef,max_state=>undef,rpm=>undef);
 my $mc=&_read_first_line("$thermal/thermal_zone0/temp");
 $out{cpu_mc}=$mc+0 if(defined $mc && $mc=~/^-?\d+$/);
 foreach my $dir (sort glob("$thermal/cooling_device*")) {
  my $type=&_read_first_line("$dir/type");
  next if(!defined $type || $type!~/fan/i);
  my $state=&_read_first_line("$dir/cur_state");
  my $max=&_read_first_line("$dir/max_state");
  $out{present}=1;
  $out{type}=$type;
  $out{state}=$state+0 if(defined $state && $state=~/^\d+$/);
  $out{max_state}=$max+0 if(defined $max && $max=~/^\d+$/);
  last;
 }
 if(defined $rpm_glob && $rpm_glob ne "") {
  foreach my $file (glob($rpm_glob)) {
   my $rpm=&_read_first_line($file);
   next if(!defined $rpm || $rpm!~/^\d+$/);
   $out{rpm}=$rpm+0;
   last;
  }
 }
 return \%out;
}

1;
