#!/usr/bin/perl
#
# pgen-madtpg.pl -- keeps the PGenerator+ connection to madTPG (madVR's test
# pattern generator) open and shows measurement patches on request.
#
#   pgen-madtpg.pl --host <madVR PC> [--ctl-port 60599] [--status FILE]
#
# The WebUI talks to it over 127.0.0.1:<ctl-port>, one JSON request per line,
# one JSON reply per line:
#   {"cmd":"show","rgb":[r,g,b],"area":10,"bg":0,"lut3d":0|1,
#    "hdr":0|1,"hdr_meta":[rx,ry,gx,gy,bx,by,wx,wy,min,max,cll,fall]}
#   {"cmd":"status"}   {"cmd":"quit"}
# rgb are signal levels (black 0.0, white 1.0). Pattern area, madVR 3D LUT
# and HDR state are only sent to madTPG when they change. The connection is
# re-established on demand if madTPG goes away. Status is written to --status
# after every change so the WebUI can report it without asking.
#
use strict;
use warnings;
use FindBin;
use lib "/usr/share/PGenerator", "$FindBin::Bin/../share/PGenerator";
use IO::Socket::INET;
use IO::Select;
use JSON::PP ();
use PGMadTPG;
use Time::HiRes ();

my %opt=(ctl_port=>60599,status=>"/tmp/pgen-madtpg.json");
while(@ARGV) {
 my $a=shift @ARGV;
 if($a eq "--host") { $opt{host}=shift @ARGV; }
 elsif($a eq "--ctl-port") { $opt{ctl_port}=int(shift @ARGV); }
 elsif($a eq "--status") { $opt{status}=shift @ARGV; }
}
die "usage: $0 --host <madVR PC>\n" unless($opt{host} && $opt{host}=~/\A[A-Za-z0-9._-]{1,253}\z/);

my $json=JSON::PP->new->canonical;
sub logmsg { print STDERR "[".scalar(localtime)."] $_[0]\n"; }

my $listen=IO::Socket::INET->new(LocalAddr=>"127.0.0.1",LocalPort=>$opt{ctl_port},Listen=>5,Proto=>"tcp",ReuseAddr=>1)
 or die "pgen-madtpg: cannot listen on 127.0.0.1:$opt{ctl_port}: $!\n";

my $m=PGMadTPG->new(host=>$opt{host},log=>\&logmsg);
my %state;          # what madTPG was last told (area/bg/lut3d/hdr/meta)
my %info=(levels=>[]);

sub write_status {
 my %s=(host=>$opt{host},connected=>$m->connected ? JSON::PP::true : JSON::PP::false,
  version=>$m->version,computer=>$m->peer_name,port=>$m->{port}||0,error=>$m->{error}||"",
  levels=>$info{levels},lut3d=>$state{lut3d},hdr=>$state{hdr},pid=>$$,updated=>time);
 my $tmp="$opt{status}.$$";
 if(open(my $fh,">",$tmp)) { print $fh $json->encode(\%s); close($fh); rename($tmp,$opt{status}); }
}

sub ensure_connected {
 return 1 if($m->connected);
 %state=();
 if($m->connect) {
  my @bw=$m->black_white_level;
  $info{levels}=\@bw;
  # Start from madTPG's real HDR state: toggling HDR makes madTPG
  # re-initialise its output, so only switch when it actually changes.
  my $hdr=$m->command("IsHdrButtonPressed");
  $state{hdr}=(defined($hdr) && $hdr eq "+") ? 1 : 0;
  write_status();
  return 1;
 }
 write_status();
 return 0;
}

# madTPG refuses pattern commands for a moment while it re-initialises its
# output (HDR switch, LUT load); retry those for up to 3 s.
sub settled {
 my ($code)=@_;
 my $deadline=Time::HiRes::time()+3;
 while(1) {
  return 1 if($code->());
  return 0 if(!$m->connected || Time::HiRes::time()>=$deadline);
  Time::HiRes::sleep(0.15);
 }
}

sub show {
 my ($req)=@_;
 my $settle=0;
 return {ok=>0,message=>$m->{error}||"madTPG is not connected"} unless(ensure_connected());
 my $rgb=$req->{rgb};
 return {ok=>0,message=>"Missing rgb"} unless(ref($rgb) eq "ARRAY" && @$rgb==3);
 # madVR 3D LUT on/off: madTPG keeps it until the connection closes.
 if(defined($req->{lut3d}) && (!defined($state{lut3d}) || $state{lut3d}!=($req->{lut3d}?1:0))) {
  return {ok=>0,message=>"madTPG refused to ".($req->{lut3d} ? "enable" : "disable")." the madVR 3D LUT"} unless($m->set_3dlut($req->{lut3d}));
  $state{lut3d}=$req->{lut3d}?1:0;
 }
 # HDR: madTPG's HDR button switches its output to HDR10; the mastering
 # metadata is sent after the switch, as madVR's own madHcNet does.
 if(defined($req->{hdr})) {
  my $hdr=$req->{hdr}?1:0;
  if(!defined($state{hdr}) || $state{hdr}!=$hdr) {
   return {ok=>0,message=>"madTPG refused to switch HDR ".($hdr ? "on" : "off")} unless($m->set_hdr_button($hdr));
   $state{hdr}=$hdr;
   $state{meta}="";
   $settle=1;
  }
  my $meta=ref($req->{hdr_meta}) eq "ARRAY" ? join("|",@{$req->{hdr_meta}}) : "";
  if($hdr && $meta ne "" && ($state{meta}||"") ne $meta) {
   if(settled(sub { $m->set_hdr_metadata(@{$req->{hdr_meta}}) })) { $state{meta}=$meta; }
   else { logmsg("madTPG did not accept SetHdrMetadata"); }
  }
 }
 my ($area,$bg)=(int($req->{area}||100),int($req->{bg}||0));
 $area=1 if($area<1); $area=100 if($area>100); $bg=0 if($bg<0); $bg=100 if($bg>100);
 if(($state{area}//-1)!=$area || ($state{bg}//-1)!=$bg) {
  logmsg("madTPG did not accept SetPatternConfig $area|$bg") unless(settled(sub { $m->set_pattern_config($area,$bg,0,20) }));
  ($state{area},$state{bg})=($area,$bg);
 }
 unless(settled(sub { $m->show_rgb(@$rgb) })) {
  write_status() unless($m->connected);
  return {ok=>0,message=>$m->connected ? "madTPG could not show the patch (is madVR installed and madTPG's window open?)" : ($m->{error}||"madTPG disconnected")};
 }
 write_status();
 return {ok=>1};
}

# Load a madVR .3dlut file (already validated by the WebUI) into madVR.
sub load_lut {
 my ($req)=@_;
 return {ok=>0,message=>$m->{error}||"madTPG is not connected"} unless(ensure_connected());
 my $path=$req->{path}||"";
 open(my $fh,"<:raw",$path) or return {ok=>0,message=>"Could not read the LUT"};
 local $/; my $data=<$fh>; close($fh);
 return {ok=>0,message=>"Not a madVR .3dlut"} unless(length($data)>96 && substr($data,0,4) eq "3DLT");
 my $offset=unpack("V",substr($data,80,4));
 return {ok=>0,message=>"The .3dlut has an invalid LUT offset"} unless($offset>=96 && $offset<length($data));
 my $slot=int($req->{slot}||0); $slot=0 if($slot<0 || $slot>4);
 logmsg("loading ".length($data)." byte 3D LUT into madVR slot $slot".($req->{hdr} ? " (HDR)" : "").($req->{save} ? ", saved" : ""));
 my $ok=$m->load_3dlut(substr($data,$offset),$slot,$req->{save},$req->{hdr});
 %state=();   # madVR selects/enables the loaded LUT; resend our state next time
 return {ok=>$ok ? 1 : 0,message=>$ok ? "" : "madVR did not accept the 3D LUT"};
}

$SIG{TERM}=$SIG{INT}=sub { $m->disconnect; unlink($opt{status}); exit 0; };
$SIG{PIPE}="IGNORE";
ensure_connected();
my $sel=IO::Select->new($listen);
while(1) {
 my @ready=$sel->can_read(1);
 # Notice a session madTPG ended (bye, closed socket) while idle.
 if($m->{sock}) { $m->_handle_unsolicited($_) for($m->_read_packets(0)); write_status() unless($m->connected); }
 for my $fh (@ready) {
  next unless($fh==$listen);
  my $client=$listen->accept or next;
  $client->autoflush(1);
  my $line="";
  my $csel=IO::Select->new($client);
  while($csel->can_read(5)) { my $n=sysread($client,my $buf,65536); last if(!$n); $line.=$buf; last if($line=~/\n/); }
  my $req=eval { $json->decode((split(/\n/,$line))[0]||"") };
  my $reply;
  if(ref($req) ne "HASH") { $reply={ok=>0,message=>"Bad request"}; }
  elsif(($req->{cmd}||"") eq "show") { $reply=show($req); }
  elsif(($req->{cmd}||"") eq "fullscreen") {
   $reply=ensure_connected() ? {ok=>$m->fullscreen($req->{on}) ? 1 : 0,message=>"madTPG did not change fullscreen"} : {ok=>0,message=>$m->{error}};
  }
  elsif(($req->{cmd}||"") eq "load3dlut") { $reply=load_lut($req); }
  elsif(($req->{cmd}||"") eq "status") { ensure_connected(); $reply={ok=>$m->connected?1:0,message=>$m->{error}||""}; }
  elsif(($req->{cmd}||"") eq "quit") {
   print $client $json->encode({ok=>1})."\n"; close($client);
   $m->disconnect; unlink($opt{status}); exit 0;
  }
  else { $reply={ok=>0,message=>"Unknown command"}; }
  print $client $json->encode($reply)."\n";
  close($client);
 }
}
