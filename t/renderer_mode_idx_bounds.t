use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);

# InitDRM() picks the scanout mode from the connector's mode list using the
# conf mode_idx. The list can be shorter than when the index was saved (a
# display without EDID leaves one mode); the real selection block is compiled
# against stub DRM types and must never index past the list.

sub read_file {
 open my $fh, '<', $_[0] or die "$_[0]: $!";
 local $/;
 return <$fh>;
}
my $tmp=tempdir(CLEANUP=>1);
my @compiler=split /\s+/,($ENV{CXX}||'c++');
my @san=('-fsanitize=address','-fno-omit-frame-pointer');
sub compile {
 my ($file,$output)=@_;
 my $pid=fork();
 die "fork: $!" if(!defined $pid);
 if(!$pid) {
  open STDOUT,'>',"$tmp/compiler.log" or die $!;
  open STDERR,'>&',\*STDOUT or die $!;
  exec @compiler,'-std=c++11','-O0',@san,$file,'-o',$output;
  exit 127;
 }
 waitpid($pid,0);
 return $?==0;
}
my $sanitize=1;
open my $probe,'>',"$tmp/probe.cpp" or die $!;
print $probe "int main(){return 0;}\n";
close $probe;
if(!compile("$tmp/probe.cpp","$tmp/probe")) {
 # No ASan on this toolchain: still run, the explicit bounds checks remain.
 $sanitize=0;
 @san=();
 plan skip_all=>'No working C++ compiler' unless compile("$tmp/probe.cpp","$tmp/probe");
}

my $harness=<<'CPP';
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <iostream>
#include <sstream>
#include <vector>
#define DRM_MODE_TYPE_PREFERRED (1<<3)
#define DRM_MODE_TYPE_USERDEF (1<<5)
struct drmModeModeInfo { uint16_t hdisplay, vdisplay; uint32_t type; };
struct drmModeConnector { int count_modes; drmModeModeInfo *modes; uint32_t encoder_id; };
struct drmModeEncoder { uint32_t crtc_id; };
struct drmModeCrtc { drmModeModeInfo mode; };
static drmModeEncoder *drmModeGetEncoder(int, uint32_t) { return NULL; }
static drmModeCrtc *drmModeGetCrtc(int, uint32_t) { return NULL; }
static void drmModeFreeEncoder(drmModeEncoder *) {}
static std::ostringstream log_sink;
static std::ostream &ofLogError() { return log_sink; }
struct ofxRPI4Window { static int mode_idx; };
int ofxRPI4Window::mode_idx=-1;
static drmModeModeInfo pick(drmModeConnector *connector, drmModeModeInfo mode) {
 int device=0; drmModeCrtc *crtc=NULL; (void)device; (void)crtc;
 // SELECTION
 return mode;
}
static int fail(const char *m) { std::fprintf(stderr,"%s\n",m); return 1; }
int main() {
 // Heap-exact arrays so an out-of-range read trips ASan.
 drmModeModeInfo *one=new drmModeModeInfo[1];
 one[0]={1920,1080,0};
 drmModeModeInfo *list=new drmModeModeInfo[3];
 list[0]={1280,720,0}; list[1]={3840,2160,DRM_MODE_TYPE_PREFERRED}; list[2]={1920,1080,0};
 drmModeModeInfo none={0,0,0};
 drmModeConnector c1={1,one,0}, c3={3,list,0}, c0={0,NULL,0};
 drmModeModeInfo m;
 ofxRPI4Window::mode_idx=2; m=pick(&c3,none);
 if(m.hdisplay!=1920) return fail("valid index not honoured");
 ofxRPI4Window::mode_idx=-1; m=pick(&c3,none);
 if(m.hdisplay!=1280) return fail("-1 must keep the default pick");
 ofxRPI4Window::mode_idx=21; m=pick(&c3,none);
 if(m.hdisplay!=3840) return fail("out-of-range index must fall back to the preferred mode");
 ofxRPI4Window::mode_idx=21; m=pick(&c1,none);
 if(m.hdisplay!=1920 || m.vdisplay!=1080) return fail("out-of-range index without a preferred mode must keep the first mode");
 ofxRPI4Window::mode_idx=-5; m=pick(&c1,none);
 if(m.hdisplay!=1920) return fail("negative index must not be used");
 drmModeModeInfo prev={640,480,0};
 ofxRPI4Window::mode_idx=0; m=pick(&c0,prev);
 if(m.hdisplay!=640) return fail("empty mode list must not be read");
 delete[] one; delete[] list;
 std::puts("mode selection stays inside the connector's mode list");
 return 0;
}
CPP

for my $flavour (['Pi 4','ofxRPI4Window'],['Pi 5','ofxRPI4Window-pi5']) {
 my ($label,$dir)=@$flavour;
 my $src=read_file("$Bin/../src/$dir/src/ofxRPI4Window.cpp");
 my ($sel)=$src=~m{// Start BiasiLinux patch for compatibility with old version\n(.*?)\n\s*//End BiasiLinux patch}s;
 ok(defined $sel,"$label: mode selection block located") or next;
 my $cpp=$harness;
 $cpp=~s{// SELECTION}{$sel};
 my $name=$dir=~s/\W/_/gr;
 open my $fh,'>',"$tmp/$name.cpp" or die $!;
 print $fh $cpp;
 close $fh;
 my $built=compile("$tmp/$name.cpp","$tmp/$name");
 ok($built,"$label: real selection block compiles") or diag(read_file("$tmp/compiler.log"));
 SKIP: {
  skip 'did not compile',1 unless $built;
  is(system("$tmp/$name"),0,"$label: mode_idx is bounds-checked".($sanitize ? ' (ASan)' : ''));
 }
}
done_testing();
