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
#       Create Pattern File Function          #
###############################################
sub pattern_patch_request_log_path (@) {
 my $path=$calman_patch_log || "/var/log/PGenerator/calman-patches.log";
 my $dir=$path;
 $dir=~s|/[^/]+$||;
 $dir="/var/log/PGenerator" if($dir eq "");
 if($dir ne "" && ! -d $dir) {
  mkdir $dir;
 }
 return (-d $dir) ? "$dir/patch-requests.log" : "/tmp/patch-requests.log";
}

sub pattern_patch_log_clean (@) {
 my $value=shift;
 my $limit=int(shift || 0);
 $value="" if(!defined $value);
 $value=~s/[\r\n]+/|/g;
 $value=~s/[\t]/ /g;
 $value=~s/\s+/ /g;
 $value=~s/\s*\|\s*/|/g;
 $value=~s/^\s+|\s+$//g;
 $value=substr($value,0,$limit) if($limit > 0 && length($value) > $limit);
 return $value;
}

sub pattern_log_patch_request (@) {
 my %f=@_;
 my $path=&pattern_patch_request_log_path();
 my $ts=eval { require Time::HiRes; Time::HiRes::time(); };
 $ts=time() if(!$ts);
 my $local=scalar(localtime());
 my $range="source_range=".($f{source_range}//"");
 my @fields=(
  sprintf("%.6f",$ts),
  "local=".&pattern_patch_log_clean($local,80),
  "source=".&pattern_patch_log_clean($f{source},80),
  "handler=create_pattern_file",
  "raw=".&pattern_patch_log_clean($f{raw},80),
  "scaled=".&pattern_patch_log_clean($f{scaled},80),
  "input_max=".&pattern_patch_log_clean($f{input_max},40),
  "bits=".&pattern_patch_log_clean($f{bits},40),
  "range=".&pattern_patch_log_clean($range,120),
  "win=".&pattern_patch_log_clean($f{win},80),
  "size=",
  "bg=".&pattern_patch_log_clean($f{bg},80),
  "meta=".&pattern_patch_log_clean($f{meta},700),
  "pattern=".&pattern_patch_log_clean($f{pattern},1800)
 );
 if(open(my $fh,">>",$path)) {
  print $fh join("\t",@fields)."\n";
  close($fh);
 }
}

sub create_pattern_file (@) {
 my $draw=shift;
 my $dim=shift;
 my $resolution=shift;
 my $rgb=shift;
 my $bg=shift;
 my $position=shift;
 my $text=shift;
 my $return_str=shift;
 my $simple=shift;
 my $requested_by=(($requested_by=shift) eq "") ? $requested_by_default : $requested_by;
 my $source_range=shift;
 my $source_max=int(shift || 0);
 my $scaling_disabled=($requested_by eq "RGB") ? 1 : 0;
 my ($min_rgb,$max_rgb)=(0,255);
 my @el_rgb=split(",",$rgb);
 my $bits="";
 my $draw_type="";
 my $new_rgb="";
 my $pattern_string="";
 return if($#el_rgb != 2);
 # HCFR, DeviceControl Simple Template,reference flow
 if($simple) {
  ($draw_type,$bits)=$draw=~/([A-Z]+)(\d+)bit/;
  $draw=$draw_type             if($draw_type ne "");
  ($min_rgb,$max_rgb)=(0,1023) if($bits == 10);
 }
 $bits=$bits_default if($bits eq "");
 $max_rgb=(1 << $bits) - 1 if($bits > 8);
 $source_max=0 if($source_max != 255 && $source_max != 1023 && $source_max != 4095);
 $max_rgb=$source_max if($source_max > 0);
 for(@el_rgb) {
  return if($_ < $min_rgb || $_ > $max_rgb);
  $new_rgb.=int($_).",";
 }
 $bg=$bg_default if($bg eq "");
 $position=$position_default if($position eq "");
 $new_rgb=~s/,$//;
 $options="TEXT";
 $options="IMAGE" if($draw eq "IMAGE");
 $dim=&round_val((split(",",$dim))[0]*($w_s/$max_x)).",".&round_val((split(",",$dim))[1]*($h_s/$max_y)) if(!$scaling_disabled);
 # calculate and check the position
 $position=&get_position($dim,$draw,$position,$scaling_disabled);
 @num_sep=split(",",$position);
 for(@num_sep) { return &error() if(/[^0-9-]/); }
 $scaling_done=1 if(!$scaling_disabled);
 # create the pattern file
 $pattern_string.="PATTERN_NAME=$pname_file\n" if($pname_file ne "");
 $pattern_string.="MOVIE_NAME=TestPattern\nBITS=$bits\n" if($simple);
 $pattern_string.="SOURCE_MAX=$source_max\n" if($source_max > 0);
 $pattern_string.="DRAW=$draw\nDIM=$dim\nRESOLUTION=$resolution\nRGB=$new_rgb\nBG=$bg\nPOSITION=$position\n";
 $pattern_string.="SOURCE_RANGE=$source_range\n" if($source_range ne "");
 $pattern_string.="$options=$text\nEND=1\n";
 $pattern_string.="FRAME_NAME=TestPattern\nFRAME=$frame_default\n" if($simple);
 return $pattern_string if($return_str);
 &pattern_log_patch_request(source=>$requested_by,
                            raw=>$rgb,
                            scaled=>$new_rgb,
                            input_max=>$max_rgb,
                            bits=>$bits,
                            source_range=>$source_range,
                            win=>$dim,
                            bg=>$bg,
                            meta=>"draw=$draw;position=$position;simple=$simple;resolution=$resolution",
                            pattern=>$pattern_string);
 open(FILE,">$command_file.tmp");
 print FILE $pattern_string;
 close(FILE);
 rename("$command_file.tmp","$command_file");
 &load_new_pattern_file("$requested_by");
 &stats("patterns",1);
}

###############################################
#          Functions Pattern Function         #
###############################################
sub execute_functions (@) {
 my $draw=shift;
 my $dim=shift;
 my $res=shift;
 my $functions=shift;
 # The name arrives from a port 85 client and every line of the file is
 # evaluated as Perl. Only a bare word plus ".server" in the daemon's own
 # directory is accepted, opened read-only (a two-argument open would run
 # a "cmd|" name through the shell).
 if(!defined $functions || $functions!~/\A\w+\.server\z/) {
  &log("Pattern: FUNCTIONS file name refused");
  return "refused";
 }
 open(my $fh,"<",$functions) or return "";
 while(<$fh>) {
  eval $_;
 }
 close($fh);
 return "";
}

###############################################
#            Pattern Video Function           #
###############################################
sub play_video(@) {
 my $program = shift;
 my $video = shift;
 my ($duration,$repeat) = split("-",shift);
 my $width = int(shift || 0);
 my $height = int(shift || 0);
 my $response="OK";
 $repeat=(defined $repeat && $repeat eq "1") ? 1 : 0;
 # Player, file and duration can come from a port 85 client. Only the two
 # players the root helper knows are started, and only through that helper
 # (which applies its own file/duration rules). Anything else used to be
 # pasted into a shell loop, i.e. arbitrary command execution.
 if(!defined $program || $program!~/\A(?:[\w.\/-]*\/)?(?:omxplayer(?:\.bin)?|pg_diag_video_player)\z/
    || !defined $video || $video eq "" || $video=~/(?:\A\/|\.\.|[\r\n\x00])/
    || $video!~/\A[A-Za-z0-9 _.\-\/()]+\z/
    || !defined $duration || $duration!~/\A\d+[smhd]?\z/) {
  &log("Video: request refused (player, file or duration not accepted)");
  return "Video request refused";
 }
 &pattern_generator_stop();
 #system("$timeout --foreground -k $duration $duration $program '$video_dir/$video' &>/dev/null");
 &create_pattern_file("$draw_default","$w_s,$h_s",$res_default,"$rgb_default","$bg_default","$position_default","","","","play_video");
 $program_video_to_kill=$program;
 $response=&sudo("PLAY_VIDEO","$program","$video","$duration","$repeat","$width","$height");
 chomp($response);
 $response=~s/^ERR://;
 $response="Video playback failed to start" if($response eq "");
 return $response;
 #&pattern_generator_start();
}

###############################################
#            Pattern Conversion               # 
###############################################
sub pc_to_video (@) {
 my $val = shift;
 $val=((219/255)*$val)+16;
 return &round_val($val);
}

###############################################
#              File Get List                 # 
###############################################
sub get_file_list (@) {
 my $dir = shift;
 my $str = "";
 opendir(DIR,"$dir");
 @dir=sort(readdir(DIR));
 closedir(DIR);
 for(@dir) {
  next if(! -f "$dir/$_");
  $str.="$_\n";
 }
 chomp($str);
 return $str;
}

###############################################
#             Pattern Get Image               #  
###############################################
sub get_pattern_image (@) {
 my $dir = shift;
 my $pattern = shift;
 my $img_content="";
 my $response="";
 my %frame = ();
 my $n_frames = 0;
 my $count = 0;
 open(FILE,"$pattern_frames/pattern.info");
 $pname_file=<FILE>;
 close(FILE);
 chomp($pname_file);
 return $none if($pname_file ne $pattern);
 opendir(DIR,"$dir");
 @dir=readdir(DIR);
 closedir(DIR);
 for(@dir) {
  @el=split("-",$_);
  $frame{$el[0]}=$_;
  $n_frames++ if (/\.png/);
 }
 # remove old preview frames
 foreach my $key (sort {$a <=> $b} keys %frame) {
  $_=$frame{$key};
  next if (!/\.png/);
  last if($count == ($n_frames-1));
  ($preview="preview-".$_)=~s/\.png$/.jpg/;
  $preview=~s/\%//g;
  unlink("$var_dir/running/$preview");
  $count++;
 }
 # convert last frame preview
 foreach my $key (sort {$b <=> $a} keys %frame) {
  $_=$frame{$key};
  next if (!/\.png/);
  ($preview="preview-".$_)=~s/\.png$/.jpg/;
  $preview=~s/\%//g;
  $size_str=$img_width."x".$img_height;
  # argv form: the frame file name carries the template's FRAME_NAME text.
  system($convert,"-resize",$size_str,"$pattern_frames/$_","$var_dir/running/$preview") if(!-f "$var_dir/running/$preview");
  return "<img src=http://\$ip_device:\$port_device/running/$preview-".time().">";
 }
 return $ok_response;
}

###############################################
#         Pattern Images Get List             # 
###############################################
sub get_patternimages_list (@) {
 my $pname = shift;
 my $str = "";
 my @arr=();
 my %img=();
 my $last="";
 my $index="";
 my $cnt=0;
 open(FILE,"$pattern_frames/pattern.info");
 $pname_file=<FILE>;
 close(FILE);
 chomp($pname_file);
 return "" if($pname ne $pname_file);
 opendir(DIR,"$pattern_frames/");
 @dir=readdir(DIR);
 closedir(DIR);
 for(@dir){
  next if($_ eq "." ||  $_ eq ".." || -d "$pattern_frames/$_");
  @el=split("-",$_);
  $index=$el[0];
  $pname=$duration=$el[1];
  $pname=~s/$split_images_string.*//;
  $duration=~s/.*$split_images_string//;
  $duration=~s/\.png//;
  $key=$index;
  next if($key eq "pattern.info");
  $key=$last="-1" if($_ =~/done$/);
  $index="Done" if($index eq "done");
  $pattern_info="$index";
  $pattern_info.=")" if($index ne "Done");
  $duration=($duration/1000000)."s" if($key ne "-1");
  $pattern_info.=" $pname $duration";
  $img{$key}=$pattern_info;
  $cnt++;
 }
 $str="Ready" if($cnt == 0 && $pname_file ne "");
 if($last ne "-1") {
  foreach $key (sort {$b<=>$a} keys %img) {
   $str.=$img{$key}."\n";
  }
 } else {
  foreach $key (sort {$a<=>$b} keys %img) {
   $str.=$img{$key}."\n";
  }
 }
 chomp($str);
 return $str;
}

###############################################
#           Pattern SaveImages                #
###############################################
sub save_images_pattern (@) {
 my $file = shift;
 my $images = shift;
 return 0 if(!&pattern_template_name_ok($file) || $file=~/\//);
 open(FILE,">$pattern_frames/pattern.info");
 print FILE $file;
 close(FILE);
 open(FILE,">","$var_dir/running/$file.save");
 close(FILE);
 &create_return_file();
 return 1;
}

###############################################
#        Client Supplied Template Names       #
###############################################
# Template names reach this module from port 85 clients (TESTTEMPLATE,
# GETCONF, SETCONF, SAVEIMAGES). They are relative names under the template
# folder: not empty, no leading "/", no "." or ".." component, no control
# characters. Opens that use them take three arguments so "|" or ">" in a
# name is just a character.
sub pattern_template_name_ok (@) {
 my $name=shift;
 my $ok=(defined $name && $name ne "" && $name!~/[\x00-\x1f\x7f]/ && $name!~/\A\//
         && !grep { $_ eq "." || $_ eq ".." || $_ eq "" } split(/\//,$name,-1)) ? 1 : 0;
 if(!$ok) {
  my $shown=defined $name ? substr($name,0,60) : "";
  $shown=~s/[\x00-\x1f\x7f]/?/g;
  &log("Pattern: template name \"$shown\" refused");
 }
 return $ok;
}

###############################################
#             Reload Pattern File             #
###############################################
sub load_new_pattern_file (@) {
 my $requested_by = shift;
 if($requested_by eq "play_video") {
  &create_return_file() if($requested_by ne $last_pattern_requested_by || $requested_by eq "");
  $last_pattern_requested_by=$requested_by;
  return;
 }
 &video_program_stop("$program_video_to_kill");
 # Ensure the renderer is alive. pattern_generator_start can fail
 # transiently due to the documented DRM-master race (a helper
 # such as pgsethdr holds DRM master while the renderer calls
 # drmSetMaster, so the renderer exits immediately). Retry up to
 # three more times with increasing delays so the next pattern
 # request doesn't silently fail to appear on the TV. This covers
 # the reference GCI flow where a CONF_HDR / apply sequence followed
 # by a SPECIALTY pattern hits the race repeatedly. Each retry
 # also calls pattern_generator_stop first to clear any stale
 # DRM-master holder before re-starting. We also wait briefly
 # after each start before checking is_running, because the
 # background system() in pattern_generator_start returns before
 # the renderer process has fully initialized. The final retry
 # uses a 3s delay to let any lingering pgsethdr/drm_override
 # DRM-master holder fully release before the renderer tries to
 # acquire master.
 if(!&pattern_generator_is_running()) {
  &pattern_generator_start(1);
  select(undef,undef,undef,0.6);
  if(!&pattern_generator_is_running()) {
   &log("load_new_pattern_file: renderer not running after first start, retrying (DRM master race)");
   select(undef,undef,undef,0.4);
   &pattern_generator_stop();
   &pattern_generator_start(1);
   select(undef,undef,undef,0.6);
  }
  if(!&pattern_generator_is_running()) {
   &log("load_new_pattern_file: renderer still not running after second start, final retry");
   select(undef,undef,undef,1.0);
   &pattern_generator_stop();
   &pattern_generator_start(1);
   select(undef,undef,undef,0.6);
  }
  if(!&pattern_generator_is_running()) {
   &log("load_new_pattern_file: renderer failed after 3 starts, waiting 3s for DRM master to settle");
   select(undef,undef,undef,3.0);
   &pattern_generator_stop();
   &pattern_generator_start(1);
   select(undef,undef,undef,0.8);
  }
  if(!&pattern_generator_is_running()) {
   &log("load_new_pattern_file: renderer failed to start after all retries — pattern will not appear on TV; a service restart will recover it");
  }
 }
 &create_return_file();
 $last_pattern_requested_by=$requested_by;
}


###############################################
#             Create Return File              #
###############################################
sub create_return_file (@) {
 my $rf="$var_dir/running/return";
 if(open(my $rfh,">",$rf)) {
  close($rfh);
 } else {
  &log("ERROR: cannot create return file $rf: $!");
 }
}

###############################################
#               Pattern Get                   #
###############################################
sub get_pattern (@) {
 my $type = shift;
 my $pattern = shift;
 my $rgb = shift;
 my $requested_by = shift;
 my $source_range = shift;
 my $source_max = int(shift || 0);
 $source_max=0 if($source_max != 255 && $source_max != 1023 && $source_max != 4095);
 my ($str,$bg,$dim,$draw_type,$pos,$res,$frame,$str_other,$image,$bits,$rules) = "";
 my %var=();
 my $pattern_dir = $pattern_templates;
 my $scaling_disabled=0;
 #
 # For HCFR or LS
 #
 if($rgb=~/;/) {
  my @el=split(";",$rgb);
  $rgb=$el[0];
  $bg=$el[1];
  $draw_type=$el[2];
  $dim=$el[3];
  $pos=$el[4];
  $res=$el[5];
  $frame=$el[6];
  $str_other=$el[7];
  $bits=$el[8] if($el[8] ne "");
  $scaling_disabled=1;
 }
 #
 # Read Pattern
 #
 $pattern_dir = "$var_dir/running/tmp" if($type eq "$test_template_ramdisk_command");
 return &error() if(!&pattern_template_name_ok($pattern));
 my $file_pattern="$pattern_dir/$pattern";
 return &error() if(!-f $file_pattern);
 my $pfh;
 open($pfh,"<",$file_pattern) or return &error();
 $first_row=<$pfh> // "";
 $first_row=<$pfh> // "" if($first_row =~/^PERMANENT=/);
 chomp($first_row);
 #
 # EVAL Pattern: refused. Any port 85 client can write a template
 # (SETCONF ...:TEMPLATE), so evaluating its body ran client code in the
 # daemon. Single EVAL= lines were already refused below.
 #
 if($first_row eq "EVALPATTERN=") {
  close($pfh);
  &log("Pattern: template $pattern refused (EVALPATTERN is not supported)");
  return &error("eval denied");
 }
 #
 # Classic Pattern
 #
 close($pfh);
 open($pfh,"<",$file_pattern) or return &error();
 while(<$pfh>) {
  $scaling_disabled=1 if(/^# SCALING=DISABLED/ || $scaling_done);
  next if($_=~/^(#|\n|\r)/);
  if($_=~/^VAR=(.*)=(.*)/) {
   $var{"$1"}=&replace_string($2,$rgb);
   next;
  }
  foreach $key (keys %var) {
   # VAR keys are regexes from the template; an invalid one used to die
   # here and take the whole daemon down.
   my $re=eval { qr/$key/ };
   if(!defined $re) {
    delete $var{$key};
    next;
   }
   $_=~s/$re/$var{$key}/g;
  }
  #
  # FRAME
  #
  if($_=~/^FRAME=DYNAMIC/) {
   $frame=$1             if($frame eq "" && /^FRAME=DYNAMIC\|\|(.*)/);
   $frame=$frame_default if($frame eq "");
   $str.="FRAME=$frame\n";
   next;
  }
  #
  # IMAGE
  #
  if($_=~/^IMAGE=DYNAMIC/) {
   $str_other=$1                if($str_other eq "" && /^IMAGE=DYNAMIC\|\|(.*)/);
   $_="IMAGE=$str_other\n";
  }
  if($_=~/^IMAGE=(.*)/) {
   $image=$1;
   $str.="IMAGE=$1\n";
   next;
  }
  #
  # TEXT
  #
  if($_=~/^TEXT=DYNAMIC/) {
   $str_other=$1            if($str_other eq "" && /^TEXT=DYNAMIC\|\|(.*)/);
   $str_other=$text_default if($str_other eq "");
   $_="TEXT=$str_other\n";
  } 
  if($_=~/^TEXT=(.*)/) {
   $str_other=&replace_string($1,$rgb);
   $str.="TEXT=$str_other\n";
   next;
  }
  #
  # DRAW
  #
  if($_=~/^DRAW=DYNAMIC/) {
   $draw_type=$1            if($draw_type eq "" && /^DRAW=DYNAMIC\|\|(.*)/);
   $draw_type=$draw_default if($draw_type eq "");
   $_="DRAW=$draw_type\n";
  } 
  if($_=~/^DRAW=(.*)/) {
   $draw_type=$1;
   return &error() if($draw_type !~/^RECTANGLE$|^CIRCLE$|^TRIANGLE$|^TEXT$|^IMAGE$/);
   $str.=$_;
   next;
  }
  #
  # DIM
  #
  if($_=~/^DIM=DYNAMIC/) {
   $dim=$1           if($dim eq "" && /^DIM=DYNAMIC\|\|(.*)/);
   $dim=$dim_default if($dim eq "");
   $_="DIM=$dim\n";
  } 
  if($_=~/^DIM=NATIVE/) {
   if($draw_type eq "IMAGE") {
    # argv form, existing files only: the image name comes from the
    # template and identify also treats "fmt:" prefixes specially.
    my $image_path=(defined $image && $image=~m{\A/}) ? $image : "./".($image // "");
    if(-f $image_path && open(my $idfh,"-|","identify","-ping","-format","%w %h",$image_path)) {
     $dim=((<$idfh>) // "")=~s/ /,/r;
     close($idfh);
    }
    $_="DIM=$dim\n" if($dim ne "");
   }
  }
  if($_=~/^DIM=(.*)\%/) {
   $sqrt=sqrt($1/100);
   $dim=&round_val($sqrt*$w_s).",".&round_val($sqrt*$h_s);
   $_="DIM=$dim\n";
  } 
  if($_=~/^DIM=(.*)/) {
   $dim=$1;
   if(!$scaling_disabled) {
    $dim=&round_val((split(",",$dim))[0]*($w_s/$max_x)).",".&round_val((split(",",$dim))[1]*($h_s/$max_y));
   }
   $_="DIM=$dim\n";
   @num_dim=split(",",$dim);
   for(@num_dim) { return &error() if(/[^0-9]/); }
   return &error() if($num_dim[0] > $w_s || $num_dim[1] > $h_s);
   $str.=$_;
   next;
  }
  #
  # MACRO
  #
    if($_=~/^MACRO=(.*)/) {
     &get_pattern($type,$1,$rgb,"MACRO",$source_range,$source_max);
   next;
  }
  #
  # EVAL DISABLED for security reason
  #
  return &error("eval denied") if($_=~/^EVAL=(.*)/);
  # 
  # POSITION
  #
  if($_=~/^POSITION=DYNAMIC/) {
   $pos=$1                if($pos eq "" && /^POSITION=DYNAMIC\|\|(.*)/);
   $pos=$position_default if($pos eq "");
   $_="POSITION=$pos\n";
  }
  if($_=~/^POSITION=(.*)/) {
   $pos=&get_position($dim,$draw_type,$1,$scaling_disabled);
   @num_sep=split(",",$1);
   for(@num_sep) { return &error() if(/[^0-9-]/); }
   @num_sep=split(",",$pos);
   for(@num_sep) { return &error() if(/[^0-9-]/); }
   $str.="POSITION=$pos\n";
   next;
  }
  #
  # BG
  #
  if($_=~/^BG=DYNAMIC/) {
   $bg=$1          if($bg eq "" && /^BG=DYNAMIC\|\|(.*)/);
   $bg=$bg_default if($bg eq "");
   $str.="BG=$bg\n";
   next;
  }
  #
  # RESOLUTION
  #
  if($_=~/^RESOLUTION=DYNAMIC/) {
   $res=$1           if($res eq "" && /^RESOLUTION=DYNAMIC\|\|(.*)/);
   $res=$res_default if($res eq "");
   $str.="RESOLUTION=$res\n";
   next;
  }
  #
  # BITS
  #
  if($_=~/^BITS=DYNAMIC/) {
   $bits=$1             if($bits eq "" && /^BITS=DYNAMIC\|\|(.*)/);
   $bits=$bits_default  if($bits eq "");
   $_="BITS=$bits\n";
  }
  #
  # RGB
  #
  if($_=~/^RGB=DYNAMIC/) {
   $rgb=$1             if($rgb eq "" && /^RGB=DYNAMIC\|\|(.*)/);
   $rgb=$rgb_default   if($rgb eq "");
   $_="RGB=$rgb\n";
  } 
  if($_=~/^RGB=(.*)/) {
   $rgb=$rgb_default if($rgb eq "");
   @num_lut=split(",",$1);
   for(@num_lut) { return &error() if(/[^0-9]/); }
   $lut=&lut($1);
   @num_lut=split(",",$lut);
   for(@num_lut) { return &error() if(/[^0-9]/); }
   $str.="RGB=$lut\n";
   next;
  }
  #
  # DEFAULT
  #
  $str.=$_;
 }
 #
 # Write definitive pattern
 #
 $bits=$bits_default if($bits eq "");
 $str=~s/^END=(.*)$/SOURCE_MAX=$source_max\nEND=$1/mg if($source_max > 0 && $str !~/^SOURCE_MAX=/m);
 $str=~s/^END=(.*)$/SOURCE_RANGE=$source_range\nEND=$1/mg if($source_range ne "");
 $str.="FRAME=$frame_default\n"  if($str !~/\n^FRAME=/m);
 open(PATTERN,">$command_file.tmp");
 print PATTERN "PATTERN_NAME=$pattern\n" if($str !~/^PATTERN_NAME=/m);
 print PATTERN "BITS=$bits\n"   if($str !~/\n^BITS=/m);
 print PATTERN $str;
 close(PATTERN);
 rename("$command_file.tmp","$command_file");
 &load_new_pattern_file("$requested_by");
 unlink("$var_dir/running/$pattern.tmp") if(-f "$var_dir/running/$pattern.tmp");
 #
 # Stats and Return
 #
 &stats("patterns",1);
 return $ok_response;
}

###############################################
#               Pattern Pos                   #
###############################################
sub get_position (@) {
 my $dim = shift;
 my $type = shift;
 my $pos = shift;
 my $scaling_disabled=shift;
 my ($w,$h)=split(",",$dim);
 my ($x,$y,$d_x,$d_y)=split(",",$pos);
 $d_x=0 if($w == $w_s);
 $d_y=0 if($h == $h_s);
 if($type eq "RECTANGLE") {
  $x=($w_s-$w)/2 if($x == -1);
  $y=($h_s-$h)/2 if($y == -1);
 }
 if($type eq "CIRCLE") {
  $x=$w_s/2 if($x == -1 && $w != $w_s);
  $y=$h_s/2 if($y == -1 && $h != $h_s);
 }
 if($type eq "TRIANGLE") {
  $x=$w_s/2 if($x == -1 && $w != $w_s);;
  $y=$h_s/2 if($y == -1 && $h != $h_s);;
 }
 $x=int($x+$d_x);
 $y=int($y+$d_y);
 $x=&round_val($x*($w_s/$max_x)) if(!$scaling_disabled && (split(",",$pos))[0] != "-1");
 $y=&round_val($y*($h_s/$max_y)) if(!$scaling_disabled && (split(",",$pos))[1] != "-1");
 return "$x,$y";
}

###############################################
#              Replace String                 #
###############################################
sub replace_string (@) {
 my $string = shift;
 my $rgb = shift;
 my $date = localtime(time);
 my $eth_interface=&get_ip("$eth_interface");
 $string=~s/\$RGB/$rgb/g;
 $string=~s/\$DATE/$date/g;
 $string=~s/\$ETH_INTERFACE/$eth_interface/g;
 return $string;
}

###############################################
#                    Lut                      #
###############################################
sub lut (@) {
 my $rgb = shift;
 ($r,$g,$b)=split(",",$rgb);
 $file=$lut_file;
 return if($file eq "" || !-f $file);
 open(LUT,$file);
 while(<LUT>) {
  next if($_=~/^#/);
  # A rule applies when each channel matches the colour or is ALL. A second
  # test used to accept any line containing ALL: it matched rules meant for
  # other colours, added nothing (its capture is not $4) and stopped the
  # search, so the rule that did apply further down was never reached.
  if($_=~/^($r|ALL),($g|ALL),($b|ALL)=(.*)/) {
   ($r_d,$g_d,$b_d)=split(",",$4);
   $r=$r+$r_d;
   $g=$g+$g_d;
   $b=$b+$b_d;
   last;
  }
 }
 close(LUT);
 return "$r,$g,$b";
}


###############################################
#             Create File Pattern             #
###############################################
sub create_tmp_file(@) {
 my $pattern_string = shift;
 my $source_range = shift;
 $pattern_string=~s/^END=(.*)$/SOURCE_RANGE=$source_range\nEND=$1/mg if($source_range ne "");
 open(FILE,">$command_file.tmp");
 print FILE $pattern_string;
 close(FILE);
 rename("$command_file.tmp","$command_file");
}

###############################################
#           Clean Pattern Files               #
###############################################
sub clean_pattern_files (@) {
 &remove_files("$var_dir/tmp","\.jpg\$");
 &remove_files("$var_dir/tmp","\.png\$");
 &remove_files("$var_dir/running","\.jpg\$");
 &remove_files("$var_dir/running","\.png\$");
 &remove_files("$var_dir/running","\.save\$");
 &remove_files("$var_dir/frames",".*");
}

###############################################
#               Round Function                #
###############################################
sub round_val (@) {
 my $value = shift;
 return int($value+0.5);
}


###############################################
#        Seed Idle Pattern File Function      #
###############################################
# The renderer has no encoded idle state. With an empty operations.txt it
# never gets past `if(entered == 0) return;` in ofApp::draw(), so nothing ever
# calls ofApp::setBackground() and the framebuffer keeps openFrameworks'
# default clear color (ofStyle bgColor, 60,60,60 in the 0.11.2 the README
# pins; openFrameworks is not vendored here) as plain RGB. On an RGB wire
# that is an unremarkable dark grey. On a YPbPr wire the same bytes are read
# as Y=Cb=Cr, which drives the chroma channels hard negative, clips red and
# blue to zero and parks the panel on its green primary until the first
# pattern lands. Measured on an LG OLED at 3840x2160: YCbCr 4:4:4 green at
# 9.7 nits / CIE 0.293,0.613 in SDR (at 8, 10 and 12 bpc, Limited and Full)
# and 26.1 nits / 0.271,0.672 in HDR10, plus 4:2:2 at 10 bpc in both — the
# only depth 4:2:2 offers, per the max_bpc coercion in webui.pm's
# color_format == 2 branch. RGB idle measures a neutral 4.2 nits and 0.000
# nits once any pattern is pushed.
#
# ofApp::setup() does call setBackground(), but ofxRPI4Window::setup() leaves
# colorspace_on=0 while ofApp::update() sets it to 1, so the next
# ofxRPI4Window::update() flips and re-runs *WindowSetup(). That rebuilds
# currentRenderer and calls ofGLProgrammableRenderer::setup(), which resets
# the style — including bgColor — back to the openFrameworks default. Any
# background set before that point is discarded.
#
# Seeding a black frame fixes it at the only layer we can ship without
# rebuilding the renderer: draw() then runs every frame and re-encodes the
# background through RGB2YCbCr(), including after that renderer rebuild.
# It also gives ofxRPI4Window::setup() a real BITS value. An empty file
# leaves bit_depth at 0, which takes `case 0:` and pins the window to an
# 8-bit surface no matter what max_bpc says.
#
# Only seeds when the file is missing or blank, so a real pattern is never
# clobbered. PATTERN_NAME=stop matches what the WebUI writes for an idle
# screen, and webui_pattern_idle_refresh_allowed() already treats "stop" and
# an empty file identically.
sub idle_pattern_text (@) {
 # Read $bits_default as the conf-change sites left it. Calling
 # sync_pattern_bits_default() here would re-derive it from max_bpc on every
 # renderer start, which overrides resolve.pm's deliberate desync ("bits_default
 # is NOT synced to max_bpc -- EGL surface is always 8bpc") on the same thread.
 my $bits=int($bits_default || 8);
 $bits=8 if($bits != 8 && $bits != 10 && $bits != 12);
 # Standard DV is the one mode whose source precision is not its BITS: the
 # tunnel keeps an 8-bit framebuffer while the shader consumes 12-bit codes,
 # and its black is the legal floor 256, not 0. Mirrors webui_pattern_set().
 my $dv=0;
 $dv=1 if(int($pgenerator_conf{"dv_status"} || 0) == 1);
 $dv=1 if(int($pgenerator_conf{"is_ll_dovi"} || 0) == 1);
 $dv=1 if(int($pgenerator_conf{"is_std_dovi"} || 0) == 1);
 # Low-latency DV is not the tunnel: the renderer draws it with the YCbCr
 # colour shader from the 10-bit surface, like HDR10 4:2:2, so it seeds the
 # 10-bit black below.
 $dv=0 if(int($pgenerator_conf{"is_ll_dovi"} || 0) == 1 && int($pgenerator_conf{"is_std_dovi"} || 0) != 1);
 # DV is always the 8-bit tunnel, whichever flag set $dv. sync_pattern_bits_default()
 # now pins $bits_default to 8 for all three DV flags, so this is belt-and-braces:
 # it also covers a caller that reaches the seeder without a fresh sync, where
 # $bits would otherwise stay at max_bpc and emit e.g. BITS=10 + SOURCE_MAX=4095 +
 # RGB=256,256,256, a 12-bit DV black floor on a 10-bit tunnel.
 # webui_pattern_effective_bits() returns 8 for dv unconditionally; match it.
 $bits=8 if($dv);
 # Keep the 10-bit idle seed on a 12 bpc link for older renderers, matching
 # webui_pattern_effective_bits(). Older ofApp::setBackground() implementations
 # treated every depth except 10 as 8-bit. On that renderer, a 12 bpc HDR10
 # YCbCr 4:4:4 bench check measured 6.9 nits at CIE 0.273,0.673 (green) with
 # BITS=12, versus 0.000 nits with BITS=10. The current renderer handles 12-bit
 # backgrounds, but a backend update can still be used with an older binary.
 #
 # The cost is that set_values() feeds BITS back into avi_info.max_bpc, so the
 # idle link sits at 10 bpc until the first real pattern: the WebUI sends 10 for
 # a 12 bpc link anyway, and Calman's first BITS=12 patch restores 12 with a
 # window rebuild. Retain this compatibility fallback for those older binaries.
 $bits=10 if($bits == 12);
 my $source_max=255;
 $source_max=1023 if($bits >= 10);
 $source_max=4095 if($dv);
 my $black=$dv ? "256,256,256" : "0,0,0";
 my $w=int($w_s || 1920);
 my $h=int($h_s || 1080);
 my $txt="PATTERN_NAME=stop\n";
 $txt.="BITS=$bits\n";
 $txt.="SOURCE_MAX=$source_max\n";
 $txt.="DRAW=RECTANGLE\n";
 $txt.="DIM=$w,$h\n";
 $txt.="RGB=$black\n";
 $txt.="BG=$black\n";
 $txt.="POSITION=0,0\n";
 # SOURCE_RANGE describes authored RGB source components, so the renderer
 # only consults it on the RGB transport (normalizeSourceValue() returns
 # early when output_format != 0). Emit it where webui_pattern_set() does,
 # including its rule that DV's inner components are always legal-range even
 # when the outer tunnel is RGB Full.
 if(int($pgenerator_conf{"color_format"} || 0) == 0) {
  my $range="FULL";
  $range="LIMITED" if($dv || int($pgenerator_conf{"rgb_quant_range"} || 0) == 1);
  $txt.="SOURCE_RANGE=$range\n";
 }
 $txt.="END=1\n";
 $txt.="FRAME=1\n";
 return $txt;
}

sub seed_idle_pattern_file (@) {
 my $existing="";
 if(-f $command_file && open(my $fh,"<",$command_file)) {
  local $/;
  $existing=<$fh>;
  close($fh);
 }
 $existing="" if(!defined $existing);
 # Anything with real content is a pattern somebody asked for. Leave it.
 return 0 if($existing=~/\S/);
 my $txt=&idle_pattern_text();
 # Stage under a pid-unique name. The shared "$command_file.tmp" is written
 # by get_pattern() and the WebUI's own pattern writer from daemon threads,
 # while this runs in the double-forked apply worker, which holds only
 # webui-apply.lock -- a lock no pattern writer takes. Two opens of one
 # fixed name can interleave into a half-parsed file, and ofApp::update()
 # feeds every field to boost::lexical_cast with no try/catch. rename() is
 # still atomic, so a unique staging name costs nothing.
 my $tmp="$command_file.seed.$$";
 if(!open(my $out,">",$tmp)) {
  &log("ERROR: cannot stage idle pattern $tmp: $!");
  return 0;
 } else {
  print $out $txt;
  close($out);
 }
 if(!rename($tmp,$command_file)) {
  &log("ERROR: cannot install idle pattern $command_file: $!");
  unlink($tmp);
  return 0;
 }
 &log("Pattern: seeded idle black frame for empty operations.txt");
 return 1;
}

return 1;
