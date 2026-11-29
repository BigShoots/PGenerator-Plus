#!/usr/bin/perl
# Ports 85 and 2100 speak framed text protocols. A web page can make the
# operator's browser POST text/plain to them (no CORS preflight), and every
# terminated chunk of that body used to run as a pattern/device command.
# A connection that opens like an HTTP request (other than the two GET
# pages port 85 serves) is now closed before any framing.
use strict;
use warnings;
no warnings qw(once);
use FindBin qw($Bin);
use Test::More;

my $root="$Bin/..";
open(my $fh,'<',"$root/usr/share/PGenerator/daemon.pm") or die $!;
my $src=do { local $/; <$fh> };
close $fh;
my ($sub)=$src=~/^(sub pattern_port_http_request \(\@\) \{.*?^\})/ms;
ok($sub,'pattern_port_http_request present in daemon.pm') or BAIL_OUT('helper missing');
our ($end_cmd_string,$end_cmd_string_calman)=("\cB\r","\x03");
eval "no strict; $sub"; die $@ if $@;
my $f=\&main::pattern_port_http_request;
my $T="\cB\r";

# browser-shaped requests
ok($f->("POST / HTTP/1.1\r\nHost: 192.168.1.5:85\r\nOrigin: http://evil.example\r\nContent-Type: text/plain\r\n\r\nREBOOT$T"),'cross-site POST to port 85 closed');
ok($f->("POST / HTTP/1.1\r\nHost: 192.168.1.5:2100\r\n\r\n\x02INIT:2.0\x03"),'POST to port 2100 closed');
ok($f->("POST / HTTP/1.1\r\n"),'POST request line alone is enough');
ok($f->("OPTIONS / HTTP/1.1\r\nHost: x\r\n\r\n"),'preflight closed');
ok($f->("HEAD / HTTP/1.1\r\n"),'HEAD closed');
ok($f->("GET /x$T"),'GET carrying a raw terminator closed');
ok($f->("XPOST\r\nHost: 192.168.1.5\r\nContent-Type: text/plain\r\n\r\nRGB=1$T"),'header lines in the first command closed');

# legitimate traffic
ok(!$f->("GET /frames/index.html HTTP/1.1\r\nHost: 192.168.1.5:85\r\n\r\n"),'served image list GET allowed');
ok(!$f->("GET /frames/1-TEST,,,,3000000.png-123 HTTP/1.1\r\nHost: 192.168.1.5:85\r\n\r\n"),'served image GET allowed');
ok(!$f->("\x02INIT:2.0\x03"),'GCI init on 2100 allowed');
ok(!$f->("\x02RGB_S:0940,0940,0940,018\x03"),'GCI pattern command allowed');
ok(!$f->("RGB=RECTANGLE;1920,1080;100;255,255,255;0,0,0;-1,-1;$T"),'classic pattern command allowed');
ok(!$f->("CMD:GET_RESOLUTION$T"),'classic CMD allowed');
ok(!$f->("UPLOAD_FILE:VIDEO:a.mp4:video/mp4:START_UPLOAD:0:10:Host: data$T"),'header-like text after the first command name is not a header line');
ok(!$f->("RGB=REC"),'partial first packet allowed (waits for more)');

# wiring: checked on every new non-RPC connection, before the GET pages and framing
my ($loop)=$src=~/(my \$rv=\$connection->recv\(\$key,1024\);.*?# GET HTML IMAGE LIST)/s;
ok($loop,'receive block found');
like($loop // '',qr/pattern_port_http_request\(\$start\)/,'check runs right after recv, before any handler');
like($loop // '',qr/!\$rpc_client\{\$connection\} && !\$pattern_http_cleared\{\$connection\}/,'RPC sockets skipped; checked until cleared');
like($src,qr/delete \$pattern_http_cleared\{\$connection\};/,'state dropped on close');

done_testing();
