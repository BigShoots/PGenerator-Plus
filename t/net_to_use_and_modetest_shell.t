#!/usr/bin/perl
# SET_NET_TO_USE (port 85 / 2100) wrote client text into
# /etc/default/rcPGenerator and the pand defaults file, both sourced as
# root by init scripts: a value like 10.10.10";reboot;" survived reboots
# as root code. modetest_connector_write() also built a single-quoted shell
# line from a PGenerator.conf value. Pins both closures.
use strict;
use warnings;
no warnings qw(once redefine prototype);
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use Test::More;

our (@SYSTEM,@WQ,@SUDO,@WRITES);
BEGIN { *CORE::GLOBAL::system=sub { push @main::SYSTEM,[@_]; $?=0; return 0; }; }
my $root="$Bin/..";
my $tmp=tempdir(CLEANUP=>1);

# ---- root helper ----
open(my $fh,'<',"$root/usr/bin/PGenerator_cmd.pl") or die $!;
my $src=do { local $/; <$fh> };
close $fh;
for my $name (qw(net_to_use_args_ok set_net_to_use)) {
 my ($sub)=$src=~/^(sub \Q$name\E\(\@\) \{.*?^\})/ms;
 ok($sub,"found $name in PGenerator_cmd.pl") or next;
 eval "no strict; $sub"; die $@ if $@;
}
our ($error_response,$pand_default_file,$rcPGenerator_default_file)=("ERR","$tmp/pand","$tmp/rcPGenerator");
my $rc_original=qq{SCALING_GOVERNOR="performance"\nAP_NET="10.10.10"\nUSB_NET="10.10.12"\nDIRECT_NET="10.10.13"\n};
sub reset_files {
 open(my $o,'>',$rcPGenerator_default_file) or die; print $o $rc_original; close $o;
 unlink $pand_default_file;
}
our $rebooted=0;
*main::read_from_file=sub { my $f=shift; local $/; open(my $h,'<',$f) or return ""; my $c=<$h>; close $h; return $c; };
*main::write_file=sub { my ($t,$f,$c)=@_; push @WRITES,$f; open(my $h,'>',$f) or die; print $h $c; close $h; return 1; };
*main::reboot=sub { $rebooted++ };

for my $bad (
 ['10','10,11,12','10";reboot;"'],
 ['10$(reboot)','10,11,12','10'],
 ['10','10,11,12;id','10'],
 ['10','10,11','10'],
 ['10','10,11,12,13,14','10'],
 ['300','10,11,12','10'],
 ['10',"10,11,12\nX=1",'10'],
) {
 reset_files(); @WRITES=(); $rebooted=0;
 my $out=do { local *STDOUT; my $buf=""; open(STDOUT,'>',\$buf); @ARGV=("SET_NET_TO_USE",@$bad); main::set_net_to_use(); close STDOUT; $buf };
 is($out,"ERR","refused: ".(join(" ",@$bad)=~s/\n/\\n/gr));
 ok(!@WRITES && !-e $pand_default_file && !$rebooted,'... nothing written, no reboot');
}
reset_files(); @WRITES=(); $rebooted=0;
@ARGV=("SET_NET_TO_USE","10","10,11,12,13","20");
main::set_net_to_use();
my $rc=main::read_from_file($rcPGenerator_default_file);
like($rc,qr/^AP_NET="10\.20\.10"$/m,'valid request rewrites AP_NET');
like($rc,qr/^DIRECT_NET="10\.20\.13"$/m,'valid request rewrites DIRECT_NET');
like(main::read_from_file($pand_default_file),qr/^PAND_NET="10\.20\.11"/,'valid request writes PAND_NET');
is($rebooted,1,'valid request reboots as before');

# ---- daemon side (command.pm) ----
{ local $SIG{__WARN__}=sub {}; do "$root/usr/share/PGenerator/variables.pm"; do "$root/usr/share/PGenerator/command.pm"; die $@ if $@; }
*main::log=sub {};
*main::sudo=sub { push @SUDO,[@_]; return "OK" };
*main::kms_connector_has_property=sub { return $_[0] eq "Colorimetry" ? 1 : 0 };
our ($is_kms,$modetest,$info_dir)=(1,"/usr/bin/modetest -M vc4","$tmp/info");
mkdir $info_dir;

@SUDO=();
main::pgenerator_cmd("SET_NET_TO_USE:10-10,11,12-10\";reboot;\"");
is(scalar(@SUDO),0,'daemon does not forward a hostile SET_NET_TO_USE');
main::pgenerator_cmd("SET_NET_TO_USE:10-10,11,12,13-20");
is_deeply($SUDO[-1],["SET_NET_TO_USE","10","10,11,12,13","20"],'daemon forwards a valid SET_NET_TO_USE');

# modetest_connector_write: capture the argv the helper would run.
*main::modetest_write_quiet=sub { push @WQ,[@_]; return 0; } if defined &main::modetest_write_quiet;
@SYSTEM=(); @WQ=();
main::modetest_connector_write(33,"max bpc","8' ; touch /tmp/pwn ; '");
my @all=(@SYSTEM,@WQ);
ok(!grep({ join(" ",@$_)=~/pwn/ } @all),'hostile property value never reaches a command');
@SYSTEM=(); @WQ=();
main::modetest_connector_write("33;id","max bpc",8);
ok(!@SYSTEM && !@WQ,'non-numeric connector id refused');
@SYSTEM=(); @WQ=();
is(main::modetest_connector_write(33,"max bpc",10),1,'valid write succeeds');
ok(!@SYSTEM,'no shell string is built');
is_deeply($WQ[0],["-w","33:max bpc:10"],'legacy-first write on a Colorimetry kernel, spec as one argv element');

done_testing();
