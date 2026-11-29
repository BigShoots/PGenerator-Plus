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
#            Write File Function              #
###############################################
sub write_file(@) {
 my $file_tmp = shift;
 my $file = shift;
 my $content = shift;
 my $do_sync = shift;
 open(FILE,">$file_tmp");
 print FILE $content;
 close(FILE);
 rename("$file_tmp","$file") if($file_tmp ne $file);
 &sync() if($do_sync);
}

###############################################
#        Locked Atomic Update Function        #
###############################################
# Read-modify-write $file as one step against every other caller of this
# function. $edit gets the current content ("" if the file is missing) and
# returns the new content, or undef to leave the file alone. Writers are
# separate processes (each privileged command is its own run), so:
#  - an exclusive flock on "$file.lock" (a file nobody deletes) covers the
#    whole read-change-write, otherwise two writers read the same text and
#    the later rename drops the other's change;
#  - the staging file is unique per process, so one writer can never rename
#    another's half-written file into place;
#  - nothing is renamed over $file unless the new text was written and
#    flushed completely (a full disk must not leave an empty conf behind).
# The lock wait is bounded by $timeout seconds. Returns 1 on success.
sub locked_file_update(@) {
 my ($file,$timeout,$edit)=@_;
 require Fcntl;
 require IO::Handle;
 my $lock;
 return 0 if(!open($lock,'>>',"$file.lock"));
 my $deadline=time()+$timeout;
 while(!flock($lock,Fcntl::LOCK_EX()|Fcntl::LOCK_NB())) {
  if(time() >= $deadline) {
   close($lock);
   return 0;
  }
  select(undef,undef,undef,0.05);
 }
 my $old="";
 if(open(my $in,'<',$file)) {
  local $/;
  $old=<$in>;
  close($in);
  $old="" if(!defined $old);
 }
 my $new=$edit->($old);
 if(!defined $new) {
  close($lock);
  return 1;
 }
 my $tmp="$file.tmp.$$";
 my $ok=0;
 if(open(my $out,'>',$tmp)) {
  $ok=(print $out $new) ? 1 : 0;
  $ok=0 if($ok && !$out->flush());
  $ok=0 if($ok && !$out->sync());
  $ok=0 if(!close($out));
 }
 $ok=0 if($ok && !rename($tmp,$file));
 unlink($tmp) if(!$ok);
 close($lock);
 return $ok;
}

###############################################
#         Read From File File Function        #
###############################################
sub read_from_file(@) {
 my $file = shift;
 my $content="";
 open(FILE,"$file");
 while(<FILE>) {
  $content.=$_;
 }
 return $content;
}

###############################################
#             Upload File Function            #
###############################################
sub upload_file(@) {
 my $name = shift;
 my $tmp_name = shift;
 my $data=shift;
 open(TMP,">$tmp_name") if(!-f "$tmp_name");
 open(TMP,">>$tmp_name");
 print TMP decode_base64($data);
 close(TMP);
}

###############################################
#       Get File Destination Function         #
###############################################
sub get_destination(@) {
 my $where = shift;
 my $dest = "$var_dir/$where";
 $dest=$pattern_images  if($where eq "IMAGES");
 $dest=$pattern_plugins if($where eq "PLUGINS");
 $dest=$pattern_video   if($where eq "VIDEO");
 return $dest;
}

###############################################
#              Remove Files Function          #
###############################################
sub remove_files(@) {
 $where = shift;
 $pattern_what = shift;
 if(-d "$where") {
  opendir(DIR,$where);
  @dir=readdir(DIR);
  for(@dir) {
   next if(!-f "$where/$_");
   next if(!/$pattern_what/);
   unlink("$where/$_");
  }
 }
}
return 1;
