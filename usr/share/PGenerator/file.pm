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
# The target is named by a port 85 client: IMAGES, PLUGINS, VIDEO, or one
# existing (non-symlink) folder directly under $var_dir. Anything else,
# such as "../etc" or "a/b", returns "" and the caller must refuse.
sub get_destination(@) {
 my $where = shift;
 return "" if(!defined $where);
 return $pattern_images  if($where eq "IMAGES");
 return $pattern_plugins if($where eq "PLUGINS");
 return $pattern_video   if($where eq "VIDEO");
 return "" if($where !~/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/);
 return "" if(-l "$var_dir/$where" || !-d "$var_dir/$where");
 return "$var_dir/$where";
}

###############################################
#        Client Supplied Path Helpers         #
###############################################
# A single file name from a client, never a path: "" for empty, ".", "..",
# or anything containing "/", "\" or a control character.
sub safe_file_name(@) {
 my $name = shift;
 return "" if(!defined $name || $name eq "" || $name eq "." || $name eq "..");
 return "" if($name =~m{[/\\\x00-\x1f\x7f]});
 return $name;
}

# Resolves the relative, already URL-decoded $path under $base. Returns the
# real path of an existing entry that is still inside the real $base once
# every symlink is followed, otherwise "".
sub path_inside(@) {
 my ($base,$path) = @_;
 return "" if(!defined $base || !defined $path || $path =~/\x00/);
 return "" if(grep { $_ eq ".." } split(/\/+/,$path));
 require Cwd;
 my $real_base = Cwd::abs_path($base);
 return "" if(!defined $real_base || !-e "$base/$path");
 my $real = Cwd::abs_path("$base/$path");
 return "" if(!defined $real);
 return $real if($real eq $real_base || index($real,"$real_base/") == 0);
 return "";
}

# Unpacks an uploaded ZIP into a private staging folder, then moves only
# regular files and folders into $dest. Entries cannot escape $dest through
# "../" or absolute names, and symlinks inside the archive are dropped.
# Returns 1 when everything was moved.
sub upload_extract_zip(@) {
 my ($zip,$dest) = @_;
 require File::Path;
 my $stage = "$upload_tmp_dir/UPLOAD_ZIP.".time().".$$";
 return 0 if(!mkdir($stage,0700));
 my $pid = fork();
 if(defined $pid && $pid == 0) {
  open(STDOUT,">","/dev/null");
  open(STDERR,">","/dev/null");
  exec($unzip,"-qq","-o","-d",$stage,$zip);
  exit 127;
 }
 my $ok = 0;
 if(defined $pid) {
  waitpid($pid,0);
  # unzip exits 1 for warnings, e.g. when it strips a "../" component.
  $ok = (($? >> 8) <= 1 && ($? & 127) == 0) ? 1 : 0;
 }
 $ok = 0 if($ok && !&upload_move_tree($stage,$dest));
 File::Path::remove_tree($stage);
 return $ok;
}

sub upload_move_tree(@) {
 my ($from,$to) = @_;
 require File::Copy;
 my $dh;
 return 0 if(!opendir($dh,$from));
 my @names = grep { $_ ne "." && $_ ne ".." } readdir($dh);
 closedir($dh);
 my $ok = 1;
 foreach my $name (@names) {
  my ($src,$dst) = ("$from/$name","$to/$name");
  if(-l $src) {
   $ok = 0;
  } elsif(-d $src) {
   if(-l $dst || (-e $dst && !-d $dst)) { $ok = 0; next; }
   if(!-d $dst && !mkdir($dst)) { $ok = 0; next; }
   $ok = 0 if(!&upload_move_tree($src,$dst));
  } elsif(-f $src) {
   unlink($dst) if(-l $dst);
   if(-d $dst || !File::Copy::move($src,$dst)) { $ok = 0; }
  } else {
   $ok = 0;
  }
 }
 return $ok;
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
