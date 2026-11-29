#!/usr/bin/perl
# Port 85 accepts template names, FUNCTIONS names, video requests, upload
# targets and image paths from any LAN client. They used to reach
# two-argument opens (a "cmd|" name ran a shell), a shell loop for video,
# string evals (EVALPATTERN templates) and unchecked joins with "../".
# These pins exercise the real helpers with hostile input.
use strict;
use warnings;
no warnings qw(once redefine prototype);
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);
use Test::More;

our @SYSTEM;
BEGIN { *CORE::GLOBAL::system=sub { push @main::SYSTEM,[@_]; return 0; }; }

my $root="$Bin/..";
my $tmp=tempdir(CLEANUP=>1);
our ($var_dir,$pattern_templates,$pattern_images,$pattern_plugins,$pattern_video,$pattern_frames,
     $command_file,$upload_tmp_dir,$unzip,$convert,$test_template_ramdisk_command,$frame_default,$bits_default);
$var_dir="$tmp/var";
$pattern_templates="$var_dir/tmp";
$pattern_images="$var_dir/images";
$pattern_plugins="$var_dir/plugins";
$pattern_video="$var_dir/video";
$pattern_frames="$var_dir/frames";
$command_file="$var_dir/running/operations.txt";
$upload_tmp_dir="$tmp/upload";
$unzip="/usr/bin/unzip";
$convert="/usr/bin/convert";
$test_template_ramdisk_command="TESTTEMPLATERAMDISK";
make_path($_) for ($pattern_templates,$pattern_images,$pattern_plugins,$pattern_video,$pattern_frames,"$var_dir/running/tmp",$upload_tmp_dir,"$tmp/outside");

for my $m (qw(file.pm pattern.pm conf.pm)) {
 local $SIG{__WARN__}=sub {};
 do "$root/usr/share/PGenerator/$m";
 die "$m: $@" if $@;
}
our @LOG; our @SUDO;
*main::log=sub { push @LOG,"@_" };
*main::stats=sub {};
*main::error=sub { my $m=shift; return defined $m && $m ne "" ? $m : "ERR" };
*main::sudo=sub { push @SUDO,[@_]; return "OK" };
*main::pattern_generator_stop=sub {};
*main::create_pattern_file=sub {};
*main::create_return_file=sub {};
*main::load_new_pattern_file=sub {};

# --- upload / delete / list targets ---
is(main::get_destination("IMAGES"),$pattern_images,'IMAGES target');
is(main::get_destination("VIDEO"),$pattern_video,'VIDEO target');
is(main::get_destination("frames"),"$var_dir/frames",'existing folder directly under var_dir');
is(main::get_destination("../outside"),'','"../" target refused');
is(main::get_destination("frames/../.."),'','nested traversal refused');
is(main::get_destination("missing"),'','missing folder refused');
is(main::safe_file_name("clip.mp4"),"clip.mp4",'plain file name kept');
is(main::safe_file_name("../clip.mp4"),'','file name with "../" refused');
is(main::safe_file_name("a/b"),'','file name with "/" refused');
is(main::safe_file_name("a\\b"),'','file name with "\\" refused');
is(main::safe_file_name(".."),'','".." refused');

# --- HTTP image paths on port 85 ---
open(my $img,'>',"$pattern_frames/1-x.png") or die; print $img "png"; close $img;
open(my $sec,'>',"$tmp/outside/secret.png") or die; print $sec "s"; close $sec;
is(main::path_inside($var_dir,"frames/1-x.png"),abs_path("$pattern_frames/1-x.png"),'image inside var_dir resolves');
is(main::path_inside($var_dir,"../outside/secret.png"),'','"../" image path refused');
is(main::path_inside($var_dir,"frames/missing.png"),'','missing file refused');
SKIP: {
 skip 'symlinks not available',1 unless eval { symlink("$tmp/outside","$var_dir/link") } && -l "$var_dir/link";
 is(main::path_inside($var_dir,"link/secret.png"),'','symlink out of var_dir refused');
}

# --- FUNCTIONS: name reached a two-argument open, lines are evaluated ---
my $marker="$tmp/functions_ran";
@SYSTEM=();
my $why=main::execute_functions("RECTANGLE","1,1","0","|perl -e \"open F,'>$marker'\" #.server");
ok(!-e $marker,'pipe in FUNCTIONS name does not start a command');
is($why,'refused','pipe in FUNCTIONS name refused');
is(main::execute_functions("RECTANGLE","1,1","0","../../tmp/x.server"),'refused','path in FUNCTIONS name refused');

# --- VIDEO: non-whitelisted players went through a shell loop ---
@SYSTEM=(); @SUDO=();
is(main::play_video("/bin/sh","evil.sh","5s"),'Video request refused','arbitrary program refused');
is(main::play_video("omxplayer.bin","x';reboot;'","5s"),'Video request refused','quote in video name refused');
is(main::play_video("omxplayer.bin","clip.mp4","5;id"),'Video request refused','shell text in duration refused');
is(scalar(@SYSTEM)+scalar(@SUDO),0,'refused requests execute nothing');
is(main::play_video("omxplayer.bin","clip.mp4","1h-1"),'OK','whitelisted player still goes to the root helper');
is($SUDO[0][0],'PLAY_VIDEO','... via PLAY_VIDEO');
is(scalar(@SYSTEM),0,'... without a shell');

# --- template names (GETCONF / SETCONF / TESTTEMPLATE / SAVEIMAGES) ---
ok(main::pattern_template_name_ok("HCFR"),'plain template name accepted');
ok(main::pattern_template_name_ok("Group/Name"),'relative sub-path accepted');
ok(!main::pattern_template_name_ok("../../etc/passwd"),'"../" template name refused');
ok(!main::pattern_template_name_ok("/etc/passwd"),'absolute template name refused');
ok(!main::pattern_template_name_ok("a\nb"),'newline in template name refused');
is(main::get_conf_pattern("../../outside/secret.png","X"),undef,'GETCONF traversal refused');
my $gc_marker="$tmp/getconf_ran";
main::get_conf_pattern("perl -e \"open F,'>$gc_marker'\"|","X");
ok(!-e $gc_marker,'GETCONF name with a pipe does not start a command');
like(main::set_conf_pattern("../../outside/planted","TEMPLATE","x"),qr/Refused/,'SETCONF traversal refused');
ok(!-e "$tmp/outside/planted",'nothing written outside the template folder');
is(main::set_conf_pattern("HCFRX","TEMPLATE","DRAW=RECTANGLE\nEND=1"),'','legitimate SETCONF TEMPLATE still writes');
ok(-f "$pattern_templates/HCFRX",'... the template file');
is(main::get_conf_pattern("HCFRX","DRAW"),'RECTANGLE','GETCONF reads a field back');
is(main::save_images_pattern("../../outside/x"),0,'SAVEIMAGES traversal refused');
ok(!-e "$tmp/outside/x.save",'... no file planted');

# --- EVALPATTERN templates ran their body as Perl in the daemon ---
our $evalpattern_ran=0;
open(my $t,'>',"$pattern_templates/EvilEval") or die;
print $t "EVALPATTERN=\n\$main::evalpattern_ran=1;\n";
close $t;
my $res=main::get_pattern("TESTTEMPLATE","EvilEval","1,1,1","test");
is($evalpattern_ran,0,'EVALPATTERN body is not evaluated');
like($res,qr/eval denied/,'EVALPATTERN answered with an error');

# --- ZIP upload: entries may not leave the target folder ---
SKIP: {
 skip 'unzip not available',3 unless -x $unzip;
 require IO::Compress::Zip;
 my $zip="$tmp/upload/u.zip";
 my $z=IO::Compress::Zip->new($zip,Name=>"ok.txt") or die;
 $z->print("fine");
 $z->newStream(Name=>"../../outside/zipslip.txt");
 $z->print("bad");
 $z->close();
 main::upload_extract_zip($zip,$pattern_video);
 ok(-f "$pattern_video/ok.txt",'normal ZIP entry extracted');
 ok(!-e "$tmp/outside/zipslip.txt",'"../" ZIP entry did not escape');
 opendir(my $dh,$upload_tmp_dir); my @left=grep { /^UPLOAD_ZIP/ } readdir($dh); closedir $dh;
 is(scalar(@left),0,'staging folder removed');
}

# --- daemon.pm call sites: no shell strings for client paths ---
open(my $dfh,'<',"$root/usr/share/PGenerator/daemon.pm") or die;
my $daemon=do { local $/; <$dfh> };
close $dfh;
unlike($daemon,qr/open\(IMG,\$img_file\)/,'image fetch no longer uses a two-argument open');
unlike($daemon,qr/\$convert -resize [^"]*'\$img_file'/,'image fetch no longer builds a convert shell line');
unlike($daemon,qr/system\("\$unzip /,'ZIP upload no longer builds an unzip shell line');
like($daemon,qr/path_inside\(\$var_dir,uri_unescape\("\$1\/\$2\.\$3"\)\)/,'image path confined to var_dir');
like($daemon,qr/safe_file_name\(\$f_name\)/,'upload/delete names go through safe_file_name');

done_testing();
