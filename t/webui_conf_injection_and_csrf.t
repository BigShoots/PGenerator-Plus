#!/usr/bin/perl
# 1. A CR/LF in a setting value reached SET_PGENERATOR_CONF and was written
#    as extra PGenerator.conf lines, e.g. "3\nota_repo_trusted=1" planted the
#    OTA trust key through an ordinary /api/config POST.
# 2. /api/reboot, /api/power and /api/restart acted on a plain GET (an
#    <img> on any web page), and any cross-site POST was processed.
# 3. Every WebUI answer carried "Access-Control-Allow-Origin: *".
use strict;
use warnings;
no warnings qw(redefine once);
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use Test::More;

my $root="$Bin/..";
my $tmp=tempdir(CLEANUP=>1);

# ---- root helper chokepoint ----
open(my $fh,'<',"$root/usr/bin/PGenerator_cmd.pl") or die $!;
my $src=do { local $/; <$fh> };
close $fh;
for my $name (qw(pgenerator_conf_pair_ok set_pgenerator_conf)) {
 my ($sub)=$src=~/^(sub \Q$name\E ?\(\@\) \{.*?^\})/ms;
 ok($sub,"found $name in PGenerator_cmd.pl") or next;
 eval "no strict; $sub"; die $@ if $@;
}
# set_pgenerator_conf writes through locked_file_update() from file.pm.
do "$root/usr/share/PGenerator/file.pm";
BAIL_OUT("file.pm has no locked_file_update") unless defined &main::locked_file_update;
our ($pattern_conf,$error_response,$ok_response)=("$tmp/PGenerator.conf","ERR","OK");
*main::write_file=sub { my ($t,$f,$c)=@_; open(my $h,'>',$f) or die; print $h $c; close $h; return 1; };
sub conf_text { local $/; open(my $h,'<',$pattern_conf) or return ""; my $c=<$h>; close $h; return $c; }
sub helper_set {
 my ($k,$v)=@_;
 my $buf="";
 { local *STDOUT; open(STDOUT,'>',\$buf); @ARGV=("SET_PGENERATOR_CONF",$k,$v); main::set_pgenerator_conf(); close STDOUT; }
 return $buf;
}
open(my $c,'>',$pattern_conf) or die; print $c "mode_idx=1\nota_repo=BigShoots/PGenerator-Plus\n"; close $c;
is(helper_set("mode_idx","3\nota_repo_trusted=1"),'ERR','LF in value refused');
is(helper_set("mode_idx","3\rota_repo_trusted=1"),'ERR','CR in value refused');
is(helper_set("mode_idx","3\x00x"),'ERR','NUL in value refused');
is(helper_set("mode_idx\nota_repo_trusted","1"),'ERR','line break in key refused');
is(helper_set(".*","1"),'ERR','regex key refused');
unlike(conf_text(),qr/ota_repo_trusted/,'conf never gained the trust key');
is(helper_set("mode_idx","3"),'OK','plain value accepted');
like(conf_text(),qr/^mode_idx=3$/m,'plain value written');
like(conf_text(),qr/^ota_repo=BigShoots\/PGenerator-Plus$/m,'other keys kept');

# ---- WebUI ----
require "$root/usr/share/PGenerator/webui.pm";
my @sudo;
local *main::sudo=sub { push @sudo,[@_]; return "OK" };
local *main::log=sub {};
local *main::webui_reload_pgenerator_conf=sub {1};
local *main::sync_pattern_bits_default=sub {1};
local *main::webui_renderer_restart_begin=sub {'restart-1'};
local *main::resolve_redraw_last=sub {1};
local *main::pg_dv_transport_mode=sub {$_[0]||'tunnel'};
local *main::pg_dv_transport_color_format=sub {'2'};
local *main::pg_dv_transport_interface=sub {'0'};
local *main::pg_dv_transport_ll_flag=sub {'0'};
local *main::pg_dv_transport_max_bpc=sub {'8'};
local *main::pg_dv_transport_std_flag=sub {'1'};
%main::pgenerator_conf=();
my ($r)=main::webui_apply_config(qq({"max_luma":"1000\nota_repo_trusted=1"}));
like($r,qr/"status":"error"/,'config POST with a line break in a value is refused');
ok(!grep({ join("|",@$_)=~/ota_repo_trusted/ } @sudo),'... and nothing reaches the root helper');

my $ref=\&main::webui_cross_site_refusal;
ok(defined &main::webui_cross_site_refusal,'cross-site guard present');
my $req=sub { my ($m,$host,$origin)=@_; return "$m /api/config HTTP/1.1\r\nHost: $host\r\n".(defined $origin ? "Origin: $origin\r\n" : "")."\r\n"; };
is($ref->($req->("POST","192.168.1.5","http://192.168.1.5"),"POST","/api/config","192.168.1.20"),'','same-origin POST by IP passes');
is($ref->($req->("POST","pgenerator.local","http://pgenerator.local"),"POST","/api/config","192.168.1.20"),'','same-origin POST by .local passes');
is($ref->($req->("POST","my-pgen.lan","http://my-pgen.lan"),"POST","/api/config","192.168.1.20"),'','same-origin POST by a custom host name passes');
is($ref->($req->("POST","192.168.1.5:80","http://192.168.1.5"),"POST","/api/config","192.168.1.20"),'','explicit :80 in Host still matches');
is($ref->($req->("POST","192.168.1.5",undef),"POST","/api/config","192.168.1.20"),'','POST without Origin (curl, scripts, companions) passes');
like($ref->($req->("POST","192.168.1.5","http://evil.example"),"POST","/api/config","192.168.1.20"),qr/Cross-site/,'foreign-origin POST refused');
like($ref->($req->("POST","192.168.1.5","null"),"POST","/api/config","192.168.1.20"),qr/Cross-site/,'opaque "null" origin refused');
is($ref->($req->("GET","192.168.1.5","http://evil.example"),"GET","/api/info","192.168.1.20"),'','GET reads are not origin-gated');
for my $p (qw(/api/reboot /api/power /api/restart)) {
 like($ref->("GET $p HTTP/1.1\r\nHost: 192.168.1.5\r\n\r\n","GET",$p,"192.168.1.20"),qr/POST/,"GET $p from the LAN refused");
 is($ref->("GET $p HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n","GET",$p,"127.0.0.1"),'',"GET $p from loopback still works (device scripts, deploy tool)");
 is($ref->("POST $p HTTP/1.1\r\nHost: 192.168.1.5\r\n\r\n","POST",$p,"192.168.1.20"),'',"POST $p from the LAN works");
}

open(my $w,'<',"$root/usr/share/PGenerator/webui.pm") or die;
my $wsrc=do { local $/; <$w> };
close $w;
unlike($wsrc,qr/Access-Control-Allow-Origin: \*/,'no wildcard CORS grant in WebUI responses');
like($wsrc,qr/webui_cross_site_refusal\(\$req,\$method,\$path,\$request_peer_ip\)/,'guard is wired into request handling');
open(my $j,'<',"$root/usr/share/PGenerator/webui-app.js") or die;
my $js=do { local $/; <$j> };
close $j;
unlike($js,qr/fetchJSON\('\/api\/(?:restart|reboot|power)'\s*,\s*\{(?![^}]*method:'POST')/,'the page calls restart/reboot/power with POST');

done_testing();
