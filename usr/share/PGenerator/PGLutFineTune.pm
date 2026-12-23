package PGLutFineTune;

# Fine tuning of a 3D LUT that is already on the TV. A set of colours is
# measured through the LUT, and the errors are turned into a small change to
# the LUT itself. Nothing from the original profiling run is needed, so any
# saved LUT can be tuned.
#
# The change is worked out in linear drive light at each measured colour and
# spread over the cube by distance. That needs a LUT with free values, so only
# SDR LUTs can be tuned: in HDR10 an LG panel takes a plain 3x3 matrix, and
# correcting that matrix as a whole did not measure better.
#
# Greys are never changed: they belong to the greyscale calibration.

use strict;
use warnings;
use Exporter qw(import);
use PGMath qw(delta_e_2000_xyz matrix3_inverse matrix3_vector_multiply);

our @EXPORT_OK=qw(fit_drive_matrix sdr_correction apply_sdr_correction
 sample_lut score_readings solve_linear);

sub _clamp { my ($v,$lo,$hi)=@_; return $v < $lo ? $lo : ($v > $hi ? $hi : $v); }

# Gaussian elimination with partial pivoting. Returns undef when singular.
sub solve_linear {
 my ($a,$b)=@_;
 my $n=scalar(@{$b});
 my @m=map { [ @{$a->[$_]},$b->[$_] ] } (0..$n-1);
 for my $c (0..$n-1) {
  my $p=$c;
  for my $r ($c+1..$n-1) { $p=$r if(abs($m[$r][$c]) > abs($m[$p][$c])); }
  return undef if(abs($m[$p][$c]) < 1e-15);
  @m[$c,$p]=@m[$p,$c];
  for my $r (0..$n-1) {
   next if($r == $c);
   my $f=$m[$r][$c]/$m[$c][$c];
   next if($f == 0);
   $m[$r][$_]-=$f*$m[$c][$_] for($c..$n);
  }
 }
 return [ map { $m[$_][$n]/$m[$_][$_] } (0..$n-1) ];
}

# Payload values run R fastest, then G, then B; 12-bit codes.
sub _payload_index { my ($n,$r,$g,$b)=@_; return 3*($r+$n*($g+$n*$b)); }

# Trilinear LUT output (0..1) for a signal triplet (0..1).
sub sample_lut {
 my ($u16,$n,$s)=@_;
 my (@i,@f);
 for my $c (0..2) {
  my $x=_clamp($s->[$c],0,1)*($n-1);
  my $k=int($x); $k=$n-2 if($k > $n-2);
  $i[$c]=$k; $f[$c]=$x-$k;
 }
 my @o=(0,0,0);
 for my $dr (0,1) { for my $dg (0,1) { for my $db (0,1) {
  my $w=($dr ? $f[0] : 1-$f[0])*($dg ? $f[1] : 1-$f[1])*($db ? $f[2] : 1-$f[2]);
  next if($w == 0);
  my $at=_payload_index($n,$i[0]+$dr,$i[1]+$dg,$i[2]+$db);
  $o[$_]+=$w*$u16->[$at+$_]/4095 for(0..2);
 }}}
 return \@o;
}

# Average Delta E 2000 of measured colours against their targets.
sub score_readings {
 my ($rows,$white)=@_;
 my ($sum,$n,$max)=(0,0,0);
 foreach my $row (@{$rows}) {
  my $de=delta_e_2000_xyz($row->{measured},$row->{target},$white);
  return undef if(!defined($de));
  $row->{delta_e_2000}=$de;
  $sum+=$de; $n++;
  $max=$de if($de > $max);
 }
 return undef if(!$n);
 return {mean=>$sum/$n,max=>$max,count=>$n};
}

# XYZ produced per unit of linear drive, fitted from the tuning reads.
# rows: {drive=>[linear r,g,b], measured=>[X,Y,Z]}
sub fit_drive_matrix {
 my ($rows)=@_;
 my @ata=map { [0,0,0] } (0..2);
 my @atb=map { [0,0,0] } (0..2);
 foreach my $row (@{$rows}) {
  my $y=$row->{measured}[1];
  next if(!$y || $y <= 0);
  my $w=1/($y*$y);
  for my $i (0..2) {
   $ata[$i][$_]+=$w*$row->{drive}[$i]*$row->{drive}[$_] for(0..2);
   $atb[$i][$_]+=$w*$row->{drive}[$i]*$row->{measured}[$_] for(0..2);
  }
 }
 my @p;
 for my $k (0..2) {
  my $x=solve_linear(\@ata,[ map { $atb[$_][$k] } (0..2) ]);
  return undef if(!$x);
  $p[$k]=$x;
 }
 # Every channel has to add light, or the fit is not describing a display.
 foreach my $c (0..2) { return undef if($p[1][$c] <= 0); }
 return \@p;
}

# rows: {signal=>[0..1], drive=>[linear], measured=>XYZ, target=>XYZ}
sub sdr_correction {
 my ($rows,$gain)=@_;
 my $p=fit_drive_matrix($rows) or return undef;
 my $inv=matrix3_inverse($p) or return undef;
 my @points;
 foreach my $row (@{$rows}) {
  my $y=$row->{target}[1];
  my $peak=0;
  foreach my $v (@{$row->{signal}}) { $peak=$v if($v > $peak); }
  next if(!$y || $y <= 0 || $peak <= 0);
  my $need=matrix3_vector_multiply($inv,[ map { $row->{target}[$_]-$row->{measured}[$_] } (0..2) ]);
  push @points,{ chroma=>[ map { $_/$peak } @{$row->{signal}} ], level=>$peak,
   per_y=>[ map { $gain*$_/$y } @{$need} ] };
 }
 return undef if(@points < 6);
 return {points=>\@points};
}

# Change in linear drive for a signal triplet whose target luminance is $y.
# Closer measured colours count more; "closer" is mostly the mix of the
# colour and only partly its brightness. Neutral counts as a measured colour
# with no error, so the change fades to nothing toward grey.
sub _sdr_delta {
 my ($corr,$s,$y,$limit)=@_;
 my $peak=$s->[0]; $peak=$s->[1] if($s->[1] > $peak); $peak=$s->[2] if($s->[2] > $peak);
 return [0,0,0] if($peak <= 0);
 my @c=map { $_/$peak } @{$s};
 my $dn=(1-$c[0])**2+(1-$c[1])**2+(1-$c[2])**2;
 my $sw=1/($dn*$dn+1e-8);
 my @acc=(0,0,0);
 foreach my $p (@{$corr->{points}}) {
  my $q=0.3*($p->{level}-$peak)**2;
  $q+=($p->{chroma}[$_]-$c[$_])**2 for(0..2);
  my $w=1/($q*$q+1e-8);
  $sw+=$w;
  $acc[$_]+=$w*$p->{per_y}[$_] for(0..2);
 }
 return [ map { _clamp($_/$sw*$y,-$limit,$limit) } @acc ];
}

# Returns new 12-bit values for a cube of $n points per side.
# order is "r_fastest" (TV payload) or "r_slowest" (.cube working order).
# target_y->(r,g,b) gives the target luminance in cd/m2 for a signal triplet.
sub apply_sdr_correction {
 my ($u16,$n,$order,$corr,$gexp,$target_y,$neutral_span)=@_;
 my @out=@{$u16};
 my $d=$n-1;
 $neutral_span||=0;
 for my $a (0..$d) { for my $g (0..$d) { for my $c (0..$d) {
  my ($r,$b)=($order eq "r_fastest") ? ($c,$a) : ($a,$c);
  my ($hi,$lo)=($r,$r);
  foreach my $v ($g,$b) { $hi=$v if($v > $hi); $lo=$v if($v < $lo); }
  next if($hi-$lo <= $neutral_span);
  my $at=3*($c+$n*($g+$n*$a));
  my @s=($r/$d,$g/$d,$b/$d);
  my @lin=map { ($u16->[$at+$_]/4095)**$gexp } (0..2);
  my $top=$lin[0]; $top=$lin[1] if($lin[1] > $top); $top=$lin[2] if($lin[2] > $top);
  my $delta=_sdr_delta($corr,\@s,$target_y->(@s),0.15*$top);
  for my $k (0..2) {
   next if($delta->[$k] == 0);
   $out[$at+$k]=int(_clamp($lin[$k]+$delta->[$k],0,1)**(1/$gexp)*4095+0.5);
  }
 }}}
 return \@out;
}


1;
