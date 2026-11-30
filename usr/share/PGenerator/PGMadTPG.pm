package PGMadTPG;
#
# madVR test pattern generator (madTPG) network protocol client.
#
# PGenerator+ can use madTPG on a Windows PC as its patch generator, so a
# measurement goes through madVR's real video pipeline (its 3D LUT, output
# levels, dithering and HDR handling). The PC only needs madTPG running with
# LAN access enabled in the madVR tray menu.
#
# The wire protocol follows DisplayCAL's MadTPGNet implementation
# (DisplayCAL/madvr.py, GPL-3.0-or-later) and madVR's published madTPG.h:
#
#   packet  = "mad." <int32 len> <uint32 crc32 of the first 8 bytes> data
#   data    = <int32 processId> <8-byte module> <int32 commandNo>
#             <int32 n> component[n] <8-byte instance>
#             <int32 n> command[n] (ASCII) <int32 n> params[n]
#   params  are ASCII text ("0.5|0.5|0.5") or binary (hello: UTF-16LE
#           key=value	 pairs); replies to commands
#           are a "reply" packet with the same commandNo, usually "+" or "-".
#
# Session: both ends send "hello" (component "", UTF-16LE key=value\t pairs);
# madTPG's hello carries component "madTPG", its instance and mvrVersion. The
# end with the numerically larger IPv4 address (or, on one host, the larger
# process id) is master and sends "confirm". Then "StartTestPattern".
# ShowRGB values are signal levels, black 0.0 and white 1.0; madTPG converts
# them to the PC's TV or PC output levels and replies once the GPU has output
# the pattern.
#
# Integers that are 64-bit on the wire (module, instance) are kept as raw
# 8-byte strings so the module also runs on 32-bit Perl builds.
#
use strict;
use warnings;
use IO::Socket::INET;
use IO::Select;
use Socket qw(inet_aton);
use Time::HiRes ();

our @PORTS=(60562,51130,54184,41916,19902);
my @CRC_TABLE;

sub crc32 {
 my ($data)=@_;
 unless(@CRC_TABLE) {
  for my $n (0..255) {
   my $c=$n;
   $c=($c & 1) ? (0xEDB88320 ^ ($c >> 1)) : ($c >> 1) for 1..8;
   $CRC_TABLE[$n]=$c;
  }
 }
 my $crc=0xFFFFFFFF;
 $crc=$CRC_TABLE[($crc ^ ord($_)) & 0xFF] ^ ($crc >> 8) for split(//,$data);
 return $crc ^ 0xFFFFFFFF;
}

sub utf16 { my ($s)=@_; $s="" unless(defined $s); return join("",map { chr(ord($_) & 0xFF).chr(ord($_) >> 8) } split(//,$s)); }
sub from_utf16 { my ($b)=@_; my $s=""; for(my $i=0;$i+1<length($b);$i+=2) { $s.=chr(unpack("v",substr($b,$i,2))); } return $s; }

sub new {
 my ($class,%a)=@_;
 my $self=bless {
  host=>$a{host}, timeout=>$a{timeout}||3, sock=>undef, buf=>"", commandno=>0,
  module=>pack("VV",($$ & 0xFFFFFFFF),0x50474D54), instance=>"\0" x 8,
  peer=>{}, confirmed=>0, error=>"", log=>$a{log},
 },$class;
 return $self;
}

sub _log { my ($self,$m)=@_; $self->{log}->($m) if($self->{log}); }

sub _assemble {
 my ($self,$command,$params,$component)=@_;
 $component="madTPG" unless(defined $component);
 $params="" unless(defined $params);
 my $commandno=++$self->{commandno};
 my $instance=($component eq "madTPG") ? $self->{instance} : ("\0" x 8);
 my $data=pack("V",$$).$self->{module}.pack("V",$commandno)
  .pack("V",length($component)).$component.$instance
  .pack("V",length($command)).$command.pack("V",length($params)).$params;
 my $head="mad.".pack("V",length($data));
 return ($commandno,$head.pack("V",crc32($head)).$data);
}

# Read whatever is available within $wait seconds into the buffer and return
# every complete packet as a hashref.
sub _read_packets {
 my ($self,$wait)=@_;
 my $sock=$self->{sock} or return ();
 my $sel=IO::Select->new($sock);
 if($sel->can_read($wait)) {
  my $chunk="";
  my $n=sysread($sock,$chunk,65536);
  if(!defined($n) || $n==0) { $self->_closed("madTPG closed the connection"); return (); }
  $self->{buf}.=$chunk;
 }
 my @out;
 while(length($self->{buf})>=12) {
  my ($magic,$len,$crc)=unpack("a4 V V",$self->{buf});
  if($magic ne "mad." || crc32(substr($self->{buf},0,8))!=$crc) { $self->_closed("Invalid packet from madTPG"); return @out; }
  last if(length($self->{buf})<12+$len);
  my $data=substr($self->{buf},12,$len);
  substr($self->{buf},0,12+$len)="";
  my %p;
  my $o=0;
  ($p{processId})=unpack("V",substr($data,$o,4)); $o+=4;
  $p{module}=substr($data,$o,8); $o+=8;
  ($p{commandNo})=unpack("V",substr($data,$o,4)); $o+=4;
  my ($n)=unpack("V",substr($data,$o,4)); $o+=4;
  $p{component}=substr($data,$o,$n); $o+=$n;
  $p{instance}=substr($data,$o,8); $o+=8;
  ($n)=unpack("V",substr($data,$o,4)); $o+=4;
  $p{command}=substr($data,$o,$n); $o+=$n;
  ($n)=unpack("V",substr($data,$o,4)); $o+=4;
  $p{params}=substr($data,$o,$n);
  push @out,\%p;
 }
 return @out;
}

sub _closed {
 my ($self,$why)=@_;
 close($self->{sock}) if($self->{sock});
 $self->{sock}=undef; $self->{confirmed}=0; $self->{buf}="";
 $self->{error}=$why;
 $self->_log("madTPG: $why");
}

sub connected { return $_[0]->{sock} && $_[0]->{confirmed} ? 1 : 0; }

sub _handle_unsolicited {
 my ($self,$p)=@_;
 if($p->{command} eq "hello") {
  my %kv=map { /^([^=]+)=(.*)$/ ? ($1,$2) : () } split(/\t/,from_utf16($p->{params}));
  if($p->{component} eq "madTPG") {
   $self->{instance}=$p->{instance};
   $self->{peer}={%kv,processId=>$p->{processId}};
  }
 } elsif($p->{command} eq "confirm") {
  $self->{confirmed}=1;
 } elsif($p->{command} eq "bye") {
  $self->_closed("madTPG ended the session");
 }
}

sub _send {
 my ($self,$command,$params,$component)=@_;
 return 0 unless($self->{sock});
 my ($no,$packet)=$self->_assemble($command,$params,$component);
 $self->_log(sprintf("-> %s #%d params=%s",$command,$no,unpack("H*",substr($params||"",0,48)))) if($ENV{PGEN_MADTPG_DEBUG});
 my $off=0;
 while($off<length($packet)) {
  my $w=syswrite($self->{sock},$packet,length($packet)-$off,$off);
  if(!defined($w) || $w<=0) { $self->_closed("Could not send to madTPG"); return 0; }
  $off+=$w;
 }
 return $no;
}

# Send a command and wait for its reply. Returns the raw reply params, or
# undef on timeout/disconnect.
sub command {
 my ($self,$command,$params,$timeout)=@_;
 $command="Exit" if($command eq "Quit");
 my $no=$self->_send($command,$params) or return undef;
 my $deadline=Time::HiRes::time()+($timeout||$self->{timeout});
 while($self->{sock}) {
  my $left=$deadline-Time::HiRes::time();
  if($left<=0) { $self->{error}="madTPG did not answer $command"; return undef; }
  for my $p ($self->_read_packets($left)) {
   $self->_log(sprintf("<- %s #%d comp=%s params=%s",$p->{command},$p->{commandNo},$p->{component},unpack("H*",substr($p->{params},0,32)))) if($ENV{PGEN_MADTPG_DEBUG});
   return $p->{params} if($p->{command} eq "reply" && $p->{commandNo}==$no);
   $self->_handle_unsolicited($p);
  }
 }
 return undef;
}

sub ok { my ($self,$command,$params,$timeout)=@_; my $r=$self->command($command,$params,$timeout); return (defined($r) && $r eq "+") ? 1 : 0; }

sub _ip_num { my ($ip)=@_; my $a=inet_aton($ip); return $a ? unpack("N",$a) : 0; }

# Connect to madTPG on $host: try its ports in turn, exchange hello, settle
# who confirms, then start the test pattern mode.
sub connect {
 my ($self)=@_;
 $self->_closed("reconnecting") if($self->{sock});
 $self->{error}="";
 my $last="";
 for my $port (@PORTS) {
  my $sock=IO::Socket::INET->new(PeerAddr=>$self->{host},PeerPort=>$port,Proto=>"tcp",Timeout=>1.5);
  unless($sock) { $last="$!"; next; }
  $sock->autoflush(1);
  $self->{sock}=$sock; $self->{buf}=""; $self->{confirmed}=0; $self->{peer}={}; $self->{port}=$port;
  my $hello=join("",map { "$_->[0]=$_->[1]\t" } (["computerName","PGENERATOR"],["userName","pgenerator"],["os","Linux"],
   ["exeFile","PGenerator+"],["exeVersion",$self->{version}||"1"],["exeDescr","PGenerator+"],["exeIcon",""]));
  $self->_send("hello",utf16($hello),"") or next;
  my $deadline=Time::HiRes::time()+4;
  while($self->{sock} && !$self->{peer}{processId} && Time::HiRes::time()<$deadline) {
   $self->_handle_unsolicited($_) for($self->_read_packets(0.25));
  }
  unless($self->{sock} && $self->{peer}{processId}) { $last="no madTPG hello on port $port"; $self->_closed($last); next; }
  my ($local,$remote)=(_ip_num($sock->sockhost),_ip_num($sock->peerhost));
  my $master=($local>$remote) || ($local==$remote && $self->{peer}{processId}<$$);
  if($master) {
   $self->_send("confirm","","") or next;
   $self->{confirmed}=1;
  } else {
   $deadline=Time::HiRes::time()+4;
   while($self->{sock} && !$self->{confirmed} && Time::HiRes::time()<$deadline) {
    $self->_handle_unsolicited($_) for($self->_read_packets(0.25));
   }
  }
  unless($self->{confirmed}) { $last="madTPG did not confirm the session"; $self->_closed($last); next; }
  unless($self->ok("StartTestPattern")) { $last="madTPG refused StartTestPattern"; $self->_closed($last); next; }
  $self->_log("madTPG: connected to $self->{host}:$port (madVR $self->{peer}{mvrVersion})");
  return 1;
 }
 $self->{error}="Could not connect to madTPG on $self->{host}".($last ne "" ? " ($last)" : "")
  .". Start madTPG and enable LAN access in the madVR tray menu.";
 return 0;
}

sub disconnect {
 my ($self)=@_;
 return unless($self->{sock});
 $self->ok("StopTestPattern",undef,2);
 $self->_send("bye","","") if($self->{sock});
 $self->_closed("disconnected");
}

sub fmt { my $v=shift; my $s=sprintf("%.8f",$v); $s=~s/0+$//; $s=~s/\.$//; return $s eq "-0" ? "0" : $s; }

# Command parameters are plain ASCII ("0.5|0.5|0.5"), as madVR's own
# madHcNet sends them; only the hello key=value block is UTF-16LE. madTPG
# rejects numeric parameters sent as UTF-16 (verified against madVR 0.92.17).
sub show_rgb { my ($self,@rgb)=@_; return $self->ok("ShowRGB",join("|",map { fmt($_) } @rgb)); }
sub set_pattern_config { my ($self,@v)=@_; return $self->ok("SetPatternConfig",join("|",map { int($_) } @v)); }
sub set_3dlut { my ($self,$on)=@_; return $self->ok($on ? "Enable3dlut" : "Disable3dlut"); }
sub set_hdr_button { my ($self,$on)=@_; return $self->ok("SetHdrButton",$on ? "+" : "-"); }
sub set_hdr_metadata { my ($self,@v)=@_; return $self->ok("SetHdrMetadata",join("|",map { fmt($_) } @v)); }

sub fullscreen { my ($self,$on)=@_; return $self->ok($on ? "EnterFullscreen" : "LeaveFullscreen",undef,10); }

# Load a madVR 3D LUT into one of madVR's slots (0 BT.709, 1 SMPTE-C,
# 2 EBU/PAL, 3 BT.2020, 4 DCI-P3). $lutdata is the LUT block of a .3dlut file
# (everything from its lut offset: the lattice plus any cal1 trailer).
# $save keeps it in madVR's settings; otherwise it lasts for the session.
sub load_3dlut {
 my ($self,$lutdata,$slot,$save,$hdr)=@_;
 my $params=pack("V V",$save ? 1 : 0,$slot).$lutdata;
 $params.=pack("V",0) if($hdr);   # HDR LUT for HDR output, not HDR-to-SDR
 return $self->ok($hdr ? "LoadHdr3dlut" : "Load3dlut",$params,300);
}

sub black_white_level {
 my ($self)=@_;
 my $r=$self->command("GetBlackWhiteLevel");
 return (defined($r) && length($r)==8) ? unpack("l<l<",$r) : ();
}

sub version { return $_[0]->{peer}{mvrVersion} || ""; }
sub peer_name { return $_[0]->{peer}{computerName} || ""; }

1;
