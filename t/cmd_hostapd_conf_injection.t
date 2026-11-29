#!/usr/bin/perl
# oldman #98: the root-side hostapd.conf writer (update_hostapd_conf in
# PGenerator_cmd.pl) put the request-derived SSID/passphrase into the
# replacement side of s///, so an SSID such as
#   "goodssid\nctrl_interface_group=0\nlogger_syslog=-1"
# wrote extra hostapd directives as root. The socket carrier
# (SET_WIFI_AP_APPLY_CONF) reaches wifi_ap_apply_conf() without the WebUI's
# control-byte guard, so the root side must refuse on its own.
# Model: t/net_to_use_and_modetest_shell.t (extract subs from the helper
# source and eval them with file I/O pointed at a temp dir).
use strict;
use warnings;
no warnings qw(once redefine);
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use File::Basename qw(dirname);
use File::Path qw(mkpath);
use Test::More;

my $tmp=tempdir(CLEANUP=>1);
open(my $fh,'<',"$Bin/../usr/bin/PGenerator_cmd.pl") or die $!;
my $src=do { local $/; <$fh> };
close $fh;
for my $name (qw(hostapd_value_ok hostapd_conf_value normalize_hostapd_ap_security update_hostapd_conf wifi_ap_apply_conf)) {
 my ($sub)=$src=~/^(sub \Q$name\E\s*\(\@\)\s*\{.*?^\})/ms;
 ok($sub,"found $name in PGenerator_cmd.pl") or next;
 eval "no strict; $sub; 1" or die $@;
}

our ($hostapd_conf,$hostapd_bin)=("$tmp/hostapd/hostapd.conf","/usr/sbin/hostapd");
our @WRITES;
our $enabled=0;
*main::read_from_file=sub { my $f=shift; local $/; open(my $h,'<',$f) or return ""; my $c=<$h>; close $h; return defined $c ? $c : ""; };
*main::write_file=sub { my ($t,$f,$c)=@_; push @WRITES,$f; open(my $h,'>',$t) or die "$t: $!"; print $h $c; close $h; rename($t,$f) if($t ne $f); return 1; };
*main::pgen_cmd_exists=sub { 1 };
*main::pgen_service_exists=sub { 1 };
*main::wifi_ap_enable_impl=sub { $enabled++; "OK" };

my $existing="interface=wlan0\ndriver=nl80211\nhw_mode=g\nchannel=11\nssid=OldNet\nwpa_passphrase=oldpassw0rd\n";
sub reset_conf {
 mkpath(dirname($hostapd_conf));
 open(my $o,'>',$hostapd_conf) or die $!; print $o $existing; close $o;
 @WRITES=(); $enabled=0;
}
sub conf { return main::read_from_file($hostapd_conf); }
sub apply {
 my @args=@_;
 my $buf="";
 { local *STDOUT; open(STDOUT,'>',\$buf) or die; local @ARGV=("WIFI_AP_APPLYCONF",@args); main::wifi_ap_apply_conf(); close STDOUT; }
 return $buf;
}
sub lines_matching { my ($re,$c)=@_; return scalar(grep { /$re/ } split(/\n/,$c)); }
sub show { my $v=shift; $v=~s/\n/\\n/g; $v=~s/\r/\\r/g; $v=~s/([\x00-\x1f\x7f])/sprintf("\\x%02x",ord($1))/ge; return $v; }

# --- the issue's payload and its variants never reach the file ---
my $inject="goodssid\nctrl_interface_group=0\nlogger_syslog=-1";
for my $case (
 [$inject,'passw0rd!'],
 ["goodssid\rctrl_interface_group=0",'passw0rd!'],
 ["goodssid\r\nlogger_syslog=-1",'passw0rd!'],
 ["nul\x00byte",'passw0rd!'],
 ["del\x7fbyte",'passw0rd!'],
 ['goodssid',"passw0rd!\nctrl_interface_group=0"],
 ['goodssid',"passw0rd!\rlogger_syslog=-1"],
 ['goodssid',"tab\tpassw0rd"],
) {
 reset_conf();
 my $out=apply(@$case);
 my $label=show($case->[0])." / ".show($case->[1]);
 like($out,qr/^ERR:/,"refused with an ERR: line: $label");
 is(scalar(@WRITES),0,"... nothing written: $label");
 is($enabled,0,"... AP not restarted: $label");
 my $c=conf();
 is($c,$existing,"... hostapd.conf byte-identical: $label");
 is(lines_matching(qr/^ssid=/,$c),1,"... exactly one ssid= line: $label");
 is(lines_matching(qr/^(ctrl_interface_group|logger_syslog)=/,$c),0,"... no injected directive line: $label");
}

# --- the writer refuses on its own, independent of its callers ---
reset_conf();
like(main::update_hostapd_conf($inject,'passw0rd!','wlan0'),qr/^ERR:/,'writer refuses a newline-bearing SSID');
like(main::update_hostapd_conf('net',"passw0rd!\nlogger_syslog=-1",'wlan0'),qr/^ERR:/,'writer refuses a newline-bearing passphrase');
like(main::update_hostapd_conf('net','passw0rd!',"wlan0\nctrl_interface_group=0"),qr/^ERR:/,'writer refuses a newline-bearing interface');
is(scalar(@WRITES),0,'... writer refusals write nothing');
is(conf(),$existing,'... hostapd.conf untouched by writer refusals');

# a fresh (missing) file is seeded from the template: the refusal must come first
unlink $hostapd_conf; @WRITES=();
like(main::update_hostapd_conf($inject,'passw0rd!','wlan0'),qr/^ERR:/,'writer refuses on the fresh-file template path');
ok(!-e $hostapd_conf && !@WRITES,'... no template file created');

# --- valid values, including replacement metacharacters, land verbatim ---
for my $case (
 ['Plain Net','passw0rd!'],
 ['dollar$1 $& \\1 \\\\ @x','pa$$w0rd\\1$&'],
 ["caf\xc3\xa9 \xf0\x9f\x93\xb6",'unicode-pass'],
 ['0','00000000'],
) {
 reset_conf();
 my ($ssid,$pass)=@$case;
 my $out=apply($ssid,$pass);
 is($out,'OK','valid apply succeeds: '.show($ssid));
 is($enabled,1,'... AP restarted once');
 my $c=conf();
 is(lines_matching(qr/^ssid=/,$c),1,'... exactly one ssid= line');
 ok((grep { $_ eq "ssid=$ssid" } split(/\n/,$c)),'... ssid line is the value byte-for-byte');
 ok((grep { $_ eq "wpa_passphrase=$pass" } split(/\n/,$c)),'... wpa_passphrase line is the value byte-for-byte');
 is(lines_matching(qr/^wpa_passphrase=/,$c),1,'... exactly one wpa_passphrase= line');
 like($c,qr/^interface=wlan0$/m,'... interface kept');
}

# fresh file: template path also writes values verbatim
unlink $hostapd_conf; @WRITES=();
is(main::update_hostapd_conf('new$net\\1','passw0rd$&','wlan0'),'OK','writer seeds a fresh file');
my $fresh=conf();
is(lines_matching(qr/^ssid=/,$fresh),1,'... fresh file has exactly one ssid= line');
like($fresh,qr/^ssid=new\$net\\1$/m,'... fresh ssid verbatim');
like($fresh,qr/^wpa_passphrase=passw0rd\$&$/m,'... fresh passphrase verbatim');

# existing guards keep their messages
reset_conf();
is(apply('','passw0rd!'),'ERR:SSID required','empty SSID keeps its message');
is(apply('net','short'),'ERR:Password must be at least 8 characters','short passphrase keeps its message');
is(scalar(@WRITES),0,'... and writes nothing');

done_testing();
