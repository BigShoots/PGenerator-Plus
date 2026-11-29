# Shared by the t/ tests that drive usr/lib/drm_override.c through
# t/fixtures/drm_override_harness.c on the host (see that file).
#   my $h=drm_override_harness_build($tmpdir);   # undef: no host C compiler
#   my @commits=drm_override_harness_run($h,$conf_text,$scenario);
# Each commit is {n=>, rc=>, errno=>, seen=>{prop_id=>value,...}} where seen
# lists the connector properties the fake kernel received.
use strict;
use warnings;
use FindBin qw($Bin);

sub drm_override_harness_build {
 my ($tmp)=@_;
 my $exe="$tmp/drm_override_harness".($^O=~/MSWin32|msys|cygwin/ ? ".exe" : "");
 for my $cc ($ENV{CC} ? (split /\s+/,$ENV{CC}) : (), 'cc', 'gcc') {
  my $pid=fork();
  die "fork: $!" if(!defined $pid);
  if(!$pid) {
   open STDOUT,'>',"$tmp/drm_override_cc.log" or exit 127;
   open STDERR,'>&',\*STDOUT or exit 127;
   exec $cc,'-std=gnu99','-O0',"-I$Bin/fixtures/drm_override_shim",
        "$Bin/fixtures/drm_override_harness.c",'-o',$exe;
   exit 127;
  }
  waitpid($pid,0);
  return $exe if($? == 0 && -x $exe);
 }
 return undef;
}

sub drm_override_harness_run {
 my ($exe,$conf,$scenario)=@_;
 my $path="$exe.conf";
 open(my $fh,'>',$path) or die "$path: $!";
 print $fh $conf;
 close $fh;
 local $ENV{DRM_OVERRIDE_TEST_CONF}=$path;
 my @commits;
 open(my $out,'-|',$exe,$scenario) or die "$exe: $!";
 while(<$out>) {
  next unless /^commit (\d+) rc=(-?\d+) errno=(\d+) seen=(\S*)/;
  my %seen=map { split /=/ } grep { length } split /,/,$4;
  push @commits,{n=>$1,rc=>$2,errno=>$3,seen=>\%seen};
 }
 close $out;
 return @commits;
}

1;
