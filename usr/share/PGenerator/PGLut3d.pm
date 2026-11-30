package PGLut3d;
#
# Correction 3D LUT for measurement patches sent through the PGenerator+
# output. A .cube or madVR .3dlut from the LUT library is applied to each
# patch's code values the way a video renderer such as madVR applies it, so a
# series measured with and without the LUT gives a before/after check.
#
# Same conventions as the Patch Companion's pgen-lut3d.h (ICC Tools repo):
#  - both formats work in signal space, 0 = black and 1 = white, whatever
#    code range the patch is carried in;
#  - .cube: LUT_3D_SIZE N, optional DOMAIN_MIN/MAX, red changing fastest,
#    output values are signal levels;
#  - madVR "3DLT" v1 (ArgyllCMS collink / PGenerator+ exporter): 2^bits nodes
#    per axis, blue changing fastest, nodes stored B,G,R uint16 LE, inputs
#    are 8-bit codes read through Input_Range, outputs code<<8 for
#    Output_Range 16 235 and v*65535 for 0 255; an optional cal1 trailer
#    holds GPU ramps applied to the full-range output;
#  - trilinear interpolation.
#
# Lookups read the eight corner nodes straight from the file, so a 100 MB
# madVR LUT is never held in memory by the WebUI's worker threads. A .cube is
# parsed once into a packed float cache file and then read the same way.
#
use strict;
use warnings;
use POSIX ();

our $LUT_DIR="/var/lib/PGenerator/lg/luts";
our $CACHE_DIR="/tmp/pgen-correction-lut";
my %meta_cache;

# Library LUT name -> absolute path, or "" when the name is not a plain file
# name in the library or the file is missing.
sub lut_path {
 my ($name)=@_;
 return "" unless(defined($name) && $name=~/\A[A-Za-z0-9][A-Za-z0-9._-]{0,112}\.(?:cube|3dlut)\z/ && $name!~/\.\./);
 my $path="$LUT_DIR/$name";
 return (-f $path) ? $path : "";
}

sub _le32 { return unpack("V",substr($_[0],$_[1],4)); }

sub _param {
 my ($params,$key)=@_;
 return $1 if($params=~/(?:^|[\r\n])\Q$key\E[ \t]+([^\r\n]*)/);
 return undef;
}

sub _load_madvr {
 my ($path,$size)=@_;
 open(my $fh,"<:raw",$path) or return (undef,"Could not open the madVR .3dlut");
 my $header="";
 read($fh,$header,96);
 return (undef,"Not a madVR .3dlut (3DLT v1) file") unless(length($header)==96 && substr($header,0,4) eq "3DLT" && _le32($header,4)==1);
 my @bits=map { _le32($header,48+4*$_) } 0..2;
 my ($in_enc,$out_bits,$out_enc,$param_off,$param_size,$lut_off,$compression,$csize,$usize)=map { _le32($header,$_) } (60,64,68,72,76,80,84,88,92);
 return (undef,"Unsupported madVR .3dlut input bit depth") unless($bits[0]==$bits[1] && $bits[1]==$bits[2] && $bits[0]>=1 && $bits[0]<=8);
 return (undef,"YCbCr madVR .3dlut files are not supported") if($in_enc!=0 || $out_enc!=0);
 return (undef,"Unsupported madVR .3dlut output bit depth") if($out_bits!=16);
 return (undef,"Compressed madVR .3dlut files are not supported") if($compression!=0);
 my $n=1<<$bits[0];
 my $lut_bytes=$n*$n*$n*6;
 return (undef,"The madVR .3dlut is truncated or has an inconsistent header")
  if($usize!=$lut_bytes || $csize!=$lut_bytes || $lut_off<96 || $lut_off+$lut_bytes>$size);
 my $params="";
 if($param_size && $param_off>=96 && $param_off<$size) {
  seek($fh,$param_off,0);
  read($fh,$params,($param_size<2048?$param_size:2048));
  $params=~s/\0.*//s;
 }
 my %m=(format=>"madvr",path=>$path,n=>$n,offset=>$lut_off,in_lo=>16,in_hi=>235,out_lo=>16,out_hi=>235,pq=>0,cal=>undef);
 my $v=_param($params,"Input_Range");
 ($m{in_lo},$m{in_hi})=($1,$2) if(defined($v) && $v=~/^\s*([\d.]+)\s+([\d.]+)/);
 $v=_param($params,"Output_Range");
 ($m{out_lo},$m{out_hi})=($1,$2) if(defined($v) && $v=~/^\s*([\d.]+)\s+([\d.]+)/);
 return (undef,"The madVR .3dlut has an invalid Input_Range or Output_Range") unless($m{in_hi}>$m{in_lo} && $m{out_hi}>$m{out_lo});
 $m{out_tv}=($m{out_lo}==0 && $m{out_hi}==255) ? 0 : 1;
 $v=_param($params,"Input_Transfer_Function");
 $m{pq}=1 if(defined($v) && $v=~/^PQ/);
 my $cal_off=$lut_off+$lut_bytes;
 if($size-$cal_off>=16+1536) {
  my $cal="";
  seek($fh,$cal_off,0);
  read($fh,$cal,16+1536);
  if(substr($cal,0,4) eq "cal1" && _le32($cal,8)==256 && _le32($cal,12)==2) {
   my @ramp=unpack("v768",substr($cal,16,1536));
   my $identity=1;
   for my $i (0..767) { $identity=0 if(abs($ramp[$i]-($i%256)*257)>1); }
   $m{cal}=\@ramp unless($identity);
  }
 }
 close($fh);
 return (\%m,"");
}

sub _load_cube {
 my ($path,$size,$mtime)=@_;
 my $base=$path; $base=~s{.*/}{};
 my $cache="$CACHE_DIR/$base.$size.$mtime.bin";
 my %m=(format=>"cube",path=>$cache,dmin=>[0,0,0],dmax=>[1,1,1],pq=>0);
 my $meta_file="$cache.meta";
 if(-f $cache && -f $meta_file && open(my $mf,"<",$meta_file)) {
  my $line=<$mf>; close($mf);
  if(defined($line) && $line=~/^(\d+) ([-\d.eE]+) ([-\d.eE]+) ([-\d.eE]+) ([-\d.eE]+) ([-\d.eE]+) ([-\d.eE]+)$/) {
   $m{n}=$1; $m{dmin}=[$2,$3,$4]; $m{dmax}=[$5,$6,$7];
   return (\%m,"");
  }
 }
 open(my $fh,"<",$path) or return (undef,"Could not open the .cube");
 my ($n,$count,$expected)=(0,0,0);
 my $packed="";
 while(my $line=<$fh>) {
  $line=~s/^\s+|\s+$//g;
  next if($line eq "" || substr($line,0,1) eq "#");
  if($line=~/^([-+]?[\d.]+(?:[eE][-+]?\d+)?)\s+([-+]?[\d.]+(?:[eE][-+]?\d+)?)\s+([-+]?[\d.]+(?:[eE][-+]?\d+)?)$/) {
   return (undef,"The .cube has data before LUT_3D_SIZE") unless($n);
   return (undef,"The .cube has more rows than LUT_3D_SIZE allows") if($count>=$expected);
   $packed.=pack("f<3",$1,$2,$3);
   $count++;
  } elsif($line=~/^LUT_3D_SIZE\s+(\d+)$/) {
   return (undef,"The .cube has an unsupported LUT_3D_SIZE") if($n || $1<2 || $1>256);
   $n=$1; $expected=$n*$n*$n;
  } elsif($line=~/^LUT_1D_SIZE/) {
   return (undef,"1D .cube LUTs are not supported");
  } elsif($line=~/^DOMAIN_(MIN|MAX)\s+(\S+)\s+(\S+)\s+(\S+)$/) {
   $m{$1 eq "MIN" ? "dmin" : "dmax"}=[$2+0,$3+0,$4+0];
  }
 }
 close($fh);
 return (undef,"The .cube has no LUT_3D_SIZE") unless($n);
 return (undef,"The .cube row count does not match LUT_3D_SIZE") unless($count==$expected);
 for my $c (0..2) { return (undef,"The .cube DOMAIN_MAX must be above DOMAIN_MIN") unless($m{dmax}[$c]>$m{dmin}[$c]); }
 $m{n}=$n;
 mkdir($CACHE_DIR,0700) unless(-d $CACHE_DIR);
 # Drop caches of older versions of this LUT before writing the new one.
 if(opendir(my $dh,$CACHE_DIR)) {
  for my $f (readdir($dh)) { unlink("$CACHE_DIR/$f") if(index($f,"$base.")==0 && "$CACHE_DIR/$f" ne $cache && "$CACHE_DIR/$f" ne $meta_file); }
  closedir($dh);
 }
 my $tmp="$cache.$$.tmp";
 open(my $out,">:raw",$tmp) or return (undef,"Could not cache the .cube");
 print $out $packed; close($out);
 rename($tmp,$cache) or return (undef,"Could not cache the .cube");
 if(open(my $mo,">","$meta_file.$$")) {
  print $mo "$n @{$m{dmin}} @{$m{dmax}}\n"; close($mo);
  rename("$meta_file.$$",$meta_file);
 }
 return (\%m,"");
}

# Parsed description of a library LUT, cached per file version.
sub load {
 my ($name)=@_;
 my $path=lut_path($name);
 return (undef,"The selected correction LUT is not in the LUT library") if($path eq "");
 my @st=stat($path);
 my $key="$path:".($st[7]||0).":".($st[9]||0);
 return ($meta_cache{$key},"") if($meta_cache{$key});
 my ($m,$error)=($name=~/\.3dlut\z/) ? _load_madvr($path,$st[7]||0) : _load_cube($path,$st[7]||0,$st[9]||0);
 return (undef,$error) unless($m);
 $meta_cache{$_}=undef for(grep { index($_,"$path:")==0 } keys %meta_cache);
 $meta_cache{$key}=$m;
 return ($m,"");
}

sub _clamp { my ($v,$lo,$hi)=@_; return $v<$lo ? $lo : ($v>$hi ? $hi : $v); }

# Signal (0 black, 1 white) in, signal out.
sub apply_signal {
 my ($m,@in)=@_;
 my $n=$m->{n};
 my (@lo,@hi,@f);
 for my $c (0..2) {
  my $x;
  if($m->{format} eq "cube") {
   $x=_clamp(($in[$c]-$m->{dmin}[$c])/($m->{dmax}[$c]-$m->{dmin}[$c]),0,1)*($n-1);
  } else {
   $x=_clamp($m->{in_lo}+$in[$c]*($m->{in_hi}-$m->{in_lo}),0,255)*($n-1)/255;
  }
  $lo[$c]=POSIX::floor($x); $lo[$c]=$n-1 if($lo[$c]>$n-1);
  $hi[$c]=$lo[$c]+1<$n ? $lo[$c]+1 : $n-1;
  $f[$c]=$x-$lo[$c];
 }
 open(my $fh,"<:raw",$m->{path}) or return ();
 my @out=(0,0,0);
 for my $corner (0..7) {
  my @idx=map { ($corner>>$_)&1 ? $hi[$_] : $lo[$_] } 0..2;
  my $w=1;
  $w*=(($corner>>$_)&1) ? $f[$_] : 1-$f[$_] for(0..2);
  next if($w==0);
  my $node="";
  if($m->{format} eq "cube") {
   seek($fh,((($idx[2]*$n+$idx[1])*$n+$idx[0])*12),0);
   read($fh,$node,12)==12 or return ();
   my @v=unpack("f<3",$node);
   $out[$_]+=$v[$_]*$w for(0..2);
  } else {
   seek($fh,$m->{offset}+((($idx[0]*$n+$idx[1])*$n+$idx[2])*6),0);
   read($fh,$node,6)==6 or return ();
   my ($b,$g,$r)=unpack("v3",$node);
   my $span=$m->{out_hi}-$m->{out_lo};
   my @raw=($r,$g,$b);
   for my $c (0..2) {
    my $code=$m->{out_tv} ? $raw[$c]/256 : $raw[$c]*255/65535;
    $out[$c]+=(($code-$m->{out_lo})/$span)*$w;
   }
  }
 }
 close($fh);
 return @out;
}

# madVR cal1 ramps on a full-range output value in 0..1.
sub apply_cal {
 my ($m,$c,$v)=@_;
 return $v unless($m->{cal});
 my $x=_clamp($v,0,1)*255;
 my $lo=POSIX::floor($x); $lo=255 if($lo>255);
 my $hi=$lo<255 ? $lo+1 : 255;
 my $f=$x-$lo;
 return ($m->{cal}[$c*256+$lo]*(1-$f)+$m->{cal}[$c*256+$hi]*$f)/65535;
}

# Apply a library LUT to a patch. Codes are in input_max scale and carry
# black/white at code_lo/code_hi (limited or full range). Returns the
# corrected codes at target_max scale with the same range convention, or an
# error string.
sub apply_patch {
 my (%a)=@_;
 my ($m,$error)=load($a{lut});
 return (undef,$error) unless($m);
 if($a{signal_mode} eq "dv") {
  return (undef,"A correction LUT cannot be applied to Dolby Vision patches");
 }
 if($m->{format} eq "madvr" && $m->{pq}!=($a{signal_mode} eq "hdr10" ? 1 : 0)) {
  return (undef,$m->{pq} ? "The selected madVR correction LUT is for HDR (PQ) content, but the patch is ".uc($a{signal_mode})
                          : "The selected madVR correction LUT is for SDR content, but the patch is ".uc($a{signal_mode}));
 }
 my ($in_lo,$in_hi)=@a{qw(in_lo in_hi)};
 my ($out_lo,$out_hi)=@a{qw(out_lo out_hi)};
 my @s=map { ($_-$in_lo)/($in_hi-$in_lo) } @{$a{rgb}};
 my @o=apply_signal($m,@s);
 return (undef,"Could not read the correction LUT") unless(@o==3);
 my @codes;
 for my $c (0..2) {
  my $v=_clamp(($out_lo+$o[$c]*($out_hi-$out_lo))/$a{target_max},0,1);
  $v=apply_cal($m,$c,$v);
  push @codes,int($v*$a{target_max}+0.5);
 }
 return (\@codes,"");
}

1;
