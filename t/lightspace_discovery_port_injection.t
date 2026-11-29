#!/usr/bin/perl
# The LightSpace discovery broadcast is unauthenticated UDP. Its port field
# used to flow unchecked into OPEN_IPTABLES_FOR_LS, which built a shell
# command line as root. Pins: the daemon-side parser only yields a decimal
# port, the root helper re-validates both values, and the helper never hands
# a string to the shell.
use strict;
use warnings;
no warnings qw(once redefine);
use FindBin qw($Bin);
use Test::More;

my $root="$Bin/..";
do "$root/usr/share/PGenerator/discovery.pm";
die $@ if $@;
ok(defined &main::lightspace_discovery_port,'discovery.pm exposes the port parser');

is(main::lightspace_discovery_port("LS:192.168.1.20:20002"),20002,'normal packet');
is(main::lightspace_discovery_port("LS:192.168.1.20:20002\r\n"),20002,'trailing CR/LF tolerated');
is(main::lightspace_discovery_port("LS:192.168.1.20:20002\x00"),20002,'trailing NUL tolerated');
is(main::lightspace_discovery_port("LS:1.2.3.4:1;reboot"),'','shell separator refused');
is(main::lightspace_discovery_port("LS:1.2.3.4:\$(id)"),'','command substitution refused');
is(main::lightspace_discovery_port("LS:1.2.3.4:80 -j DROP"),'','extra iptables words refused');
is(main::lightspace_discovery_port("LS:1.2.3.4:0"),'','port 0 refused');
is(main::lightspace_discovery_port("LS:1.2.3.4:65536"),'','port above 65535 refused');
is(main::lightspace_discovery_port("LS:1.2.3.4:"),'','empty port refused');
is(main::lightspace_discovery_port("LS"),'','no colon refused');

# Root helper: pull the two subs out of PGenerator_cmd.pl (the script runs
# actions at load time, so it cannot simply be required).
open(my $fh,'<',"$root/usr/bin/PGenerator_cmd.pl") or die $!;
my $src=do { local $/; <$fh> };
close $fh;
for my $name (qw(ls_iptables_args_ok open_iptables_for_ls)) {
 my ($sub)=$src=~/^(sub \Q$name\E\(\@\) \{.*?^\})/ms;
 ok($sub,"found $name in PGenerator_cmd.pl") or next;
 eval "no strict; $sub"; die $@ if $@;
}

ok(main::ls_iptables_args_ok("192.168.1.20","20002"),'valid pair accepted');
ok(!main::ls_iptables_args_ok("192.168.1.20","1;reboot"),'port with shell text refused');
ok(!main::ls_iptables_args_ok("192.168.1.20","70000"),'port out of range refused');
ok(!main::ls_iptables_args_ok("192.168.1.256","80"),'octet above 255 refused');
ok(!main::ls_iptables_args_ok("1.2.3.4;id","80"),'address with shell text refused');
ok(!main::ls_iptables_args_ok("1.2.3.4\n","80"),'address with newline refused');

our ($ip,$iptables)=("/sbin/ip","/sbin/iptables");
our (@CAPTURE,@QUIET,@SYSTEM);
*main::pgen_capture=sub { push @CAPTURE,[@_]; return "192.168.1.20 dev eth0 src 192.168.1.10\n"; };
*main::pgen_system_quiet=sub { push @QUIET,[@_]; return 1; };
# Compile-time override: the string-eval'd subs above are compiled at run
# time, after this, so their system() calls land here.
BEGIN { *CORE::GLOBAL::system=sub { push @main::SYSTEM,[@_]; return 0; }; }

@ARGV=("OPEN_IPTABLES_FOR_LS","192.168.1.20","1;touch /tmp/pwn");
main::open_iptables_for_ls();
is(scalar(@CAPTURE)+scalar(@QUIET)+scalar(@SYSTEM),0,'hostile port: nothing executed');

@ARGV=("OPEN_IPTABLES_FOR_LS","192.168.1.20","20002");
main::open_iptables_for_ls();
is(scalar(@SYSTEM),1,'valid request inserts one rule');
ok(@{$SYSTEM[0]}>1,'iptables is called with an argv list, not a shell string');
is_deeply($SYSTEM[0],["/sbin/iptables","-I","OUTPUT","-p","tcp","-d","192.168.1.20/32","--dport",20002,"-j","ACCEPT"],'rule arguments');
is_deeply($CAPTURE[0],["/sbin/ip","route","get","192.168.1.20"],'route probe is an argv list');

done_testing();
